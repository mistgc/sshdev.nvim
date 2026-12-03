--- Per-workspace development environments (DevEnv).
---
--- Selection belongs to the REMOTE WORKSPACE, not to the reusable Neovim
--- profile: the source of truth is
---
---   <remote root>/workspace-profiles/--<host>--<ws>--/devenv.json
---
--- Missing files and `{}` mean fully automatic detection. Python detects
--- `<workspace>/.venv`; Node reads `.nvmrc` / `.node-version` and resolves an
--- already-installed exact version through nvm. Nothing is ever installed,
--- downloaded or executed from a project file.
---
--- The client owns mutations: `:SshDevDevenv` in an attached remote UI is
--- forwarded through the existing control channel, and only the client
--- persists intent, resolves environments, updates the active snapshot and
--- pushes the complete snapshot to the running server.

local Remote = require('sshdev.devenv.remote')
local Snapshot = require('sshdev.devenv.snapshot')
local Store = require('sshdev.devenv.store')
local Proc = require('sshdev.proc')
local Util = require('sshdev.util')

local M = {}

---Explicit registry; adapters are never discovered from the filesystem.
M.adapters = {
  python = require('sshdev.devenv.python'),
  node = require('sshdev.devenv.node'),
}

local state = {
  generation = 0,
  dest = nil,
  workspace_profile = nil,
  store = nil,
  intents = {},
  snapshot = nil,
  load_error = nil,
}

local function identity(parsed, layout)
  return {
    dest = Util.format_dest(parsed),
    workspace_profile = layout and layout.workspace_profile or nil,
  }
end

local function matches_state(parsed, workspace_profile)
  if not parsed then
    return false
  end
  if state.dest ~= Util.format_dest(parsed) then
    return false
  end
  local wanted = workspace_profile or parsed.workspace_profile
  if not wanted then
    return false
  end
  if state.workspace_profile and wanted ~= state.workspace_profile then
    return false
  end
  return true
end

---Forget the active DevEnv snapshot (new flow / teardown).
function M.clear()
  state.generation = state.generation + 1
  state.dest = nil
  state.workspace_profile = nil
  state.store = nil
  state.intents = {}
  state.snapshot = nil
  state.load_error = nil
  state.pending = 0
  state.pending_owner = nil
end

---Resolve all registered languages for one intent set.
---@param ctx table
---@param intents table<string, table>
---@param opts table|nil { strict = boolean }
---@return table? snapshot
---@return string? err
---@return string[] warnings
local function resolve_intents(ctx, intents, opts)
  opts = opts or {}
  local strict = opts.strict ~= false
  local results, warnings = {}, {}
  local fatal

  for _, language in ipairs(Snapshot.REGISTRY_ORDER) do
    local adapter = M.adapters[language]
    local intent = intents[language]
    if ctx.invalid and ctx.invalid[language] then
      results[language] = {
        intent = 'invalid',
        status = 'invalid',
        info = { status = 'invalid', error = ctx.invalid[language] },
      }
    elseif intent and intent.mode == 'off' then
      results[language] = {
        intent = 'off',
        status = 'off',
        info = { status = 'off' },
      }
    elseif adapter then
      local delta, err, resolution = adapter.resolve(ctx, intent)
      if err then
        if intent then
          if strict then
            fatal = fatal or err
          else
            warnings[#warnings + 1] = err
            results[language] = {
              intent = Store.describe_intent(intent),
              status = 'error',
              info = { error = err },
            }
          end
        else
          warnings[#warnings + 1] = err
          results[language] = {
            intent = 'auto',
            status = 'error',
            info = { error = err },
          }
        end
      elseif delta then
        local info = vim.deepcopy(resolution or {})
        local warn = info.warning
        local result_note = info.note
        if result_note then
          Util.log('devenv: %s: %s', language, result_note)
        end
        info.warning, info.note = nil, nil
        if warn then
          warnings[#warnings + 1] = warn
        end
        results[language] = {
          intent = Store.describe_intent(intent),
          status = 'active',
          delta = delta,
          info = info,
          warning = warn,
        }
      else
        local resolution2 = resolution or {}
        local warn = resolution2.warning
        if warn then
          warnings[#warnings + 1] = warn
        end
        if resolution2.note then
          Util.log('devenv: %s: %s', language, resolution2.note)
        end
        results[language] = {
          intent = Store.describe_intent(intent),
          status = resolution2.status or 'not_detected',
          info = {
            status = resolution2.status or 'not_detected',
            warning = warn,
            note = resolution2.note,
          },
          warning = warn,
        }
      end
    end
  end

  if fatal then
    return nil, fatal, warnings
  end
  local snapshot, cerr = Snapshot.compose({
    parsed = ctx.parsed,
    layout = ctx.layout,
    results = results,
    warnings = warnings,
  })
  if not snapshot then
    return nil, cerr, warnings
  end
  return snapshot, nil, warnings
end

---Fetch and validate persisted intent. Transport failures are logged (the
---bootstrap step reports the real connection error); invalid intent warns and
---does not activate that language.
---@param cfg table
---@param parsed table
---@param layout table
---@return table state
function M.load(cfg, parsed, layout)
  state.generation = state.generation + 1
  local ident = identity(parsed, layout)
  state.dest = ident.dest
  state.workspace_profile = ident.workspace_profile
  state.snapshot = nil
  state.load_error = nil

  local ctx = {
    cfg = cfg,
    parsed = parsed,
    layout = layout,
    workspace = layout.workspace,
    workspace_profile = layout.workspace_profile,
    workspace_profile_key = layout.workspace_profile_key,
    remote_root = layout.root,
    home = layout.home,
    runner = Remote.runner(cfg, parsed),
  }
  local content, err = Store.fetch(ctx)
  if err then
    state.store = nil
    state.intents = {}
    state.load_error = err
    Util.log('devenv: %s; continuing without a development environment', err)
    return state
  end
  local loaded = Store.parse(content, content ~= nil)
  state.store = loaded
  state.intents = loaded.intents or {}

  if loaded.corrupt then
    Util.notify(
      ('devenv.json is unusable (%s) — no development environment was activated; the file was left untouched'):format(
        loaded.reason
      ),
      vim.log.levels.WARN
    )
  end
  for _, warning in ipairs(loaded.warnings or {}) do
    Util.notify(warning, vim.log.levels.WARN)
  end
  return state
end

---Resolve the active intent into a snapshot. Explicit failures are fatal
---(strict), automatic failures are warnings. `opts.strict = false` is for
---status output, which reports rather than aborts.
---@param cfg table
---@param parsed table
---@param layout table
---@param opts table|nil
---@return table? snapshot
---@return string? err
function M.resolve(cfg, parsed, layout, opts)
  opts = opts or {}
  if not state.store or not matches_state(parsed, layout and layout.workspace_profile) then
    M.load(cfg, parsed, layout)
  end
  if state.load_error then
    return nil, nil
  end
  local gen = state.generation
  local ctx = {
    cfg = cfg,
    parsed = parsed,
    layout = layout,
    workspace = layout.workspace,
    workspace_profile = layout.workspace_profile,
    workspace_profile_key = layout.workspace_profile_key,
    remote_root = layout.root,
    home = layout.home,
    generation = gen,
    invalid = (state.store and state.store.invalid) or {},
    runner = Remote.runner(cfg, parsed),
  }
  local snapshot, err, warnings = resolve_intents(ctx, state.intents, opts)
  if err then
    return nil, err
  end
  if gen ~= state.generation then
    return nil, nil -- a newer flow selected another workspace
  end
  state.snapshot = snapshot
  for _, warning in ipairs(warnings or {}) do
    Util.notify(warning, vim.log.levels.WARN)
  end
  return snapshot
end

---Load + resolve, the connect/install/sync preparation step.
---@param cfg table
---@param parsed table
---@param layout table
---@param opts table|nil
---@return table? snapshot
---@return string? err
function M.prepare(cfg, parsed, layout, opts)
  M.load(cfg, parsed, layout)
  if state.load_error then
    return nil, nil
  end
  return M.resolve(cfg, parsed, layout, opts)
end

---The active snapshot for this destination/workspace profile, or nil.
---@param parsed table
---@return table? snapshot
function M.active_for(parsed)
  if not state.snapshot or not matches_state(parsed) then
    return nil
  end
  return state.snapshot
end

---`export`/`unset`/PATH fragment prepended to every remote script. Only the
---workspace that is being prepared has an active snapshot, so one workspace's
---selection cannot leak into another.
---@param parsed table
---@return string
function M.script_prefix(parsed)
  return Snapshot.render_shell(M.active_for(parsed))
end

---Non-secret ownership manifest for the start script ('' when inactive).
---@param parsed table
---@return string
function M.manifest(parsed)
  local snapshot = M.active_for(parsed)
  return snapshot and snapshot.manifest_json or ''
end

---Push the complete snapshot into a RUNNING server.
---@param ctx table { control, snapshot|nil }
---@return boolean pushed
function M.push(ctx)
  local control = ctx.control
  local snapshot = ctx.snapshot or state.snapshot
  if not snapshot then
    return false
  end
  if not control or type(control.ch) ~= 'number' then
    return false
  end
  local profile = snapshot.workspace_profile
  if type(profile) ~= 'string' or profile == '' then
    snapshot.applied = false
    return false
  end
  local payload = {
    env = snapshot.env,
    unset = snapshot.unset,
    path = snapshot.path_prepend,
    manifest = snapshot.manifest_json,
  }
  local ok, sent = pcall(
    vim.fn.rpcnotify,
    control.ch,
    'nvim_exec_lua',
    Snapshot.RUNTIME_CHUNK,
    { profile, payload }
  )
  snapshot.applied = ok and sent ~= 0 and sent ~= false
  if snapshot.applied then
    Util.log('devenv: snapshot pushed to the running server (%s)', profile)
  else
    Util.log('devenv: the running server could not be updated; it applies on the next attach')
  end
  return snapshot.applied
end

---Run the same runtime transition in THIS nvim (tests and remote-side use).
---@param snapshot table
function M.apply_runtime(snapshot)
  local f = assert(load(Snapshot.RUNTIME_CHUNK))
  f(snapshot.workspace_profile or '', {
    env = snapshot.env or {},
    unset = snapshot.unset or {},
    path = snapshot.path_prepend or {},
    manifest = snapshot.manifest_json,
  })
end

---Short summary for :SshDevStatus.
---@return string? line
function M.status_line()
  local snapshot = state.snapshot
  if not snapshot then
    return nil
  end
  local parts = {}
  for _, language in ipairs(Snapshot.REGISTRY_ORDER) do
    local env = snapshot.environments[language]
    if env then
      local text
      if env.status == 'active' then
        text = ('%s %s'):format(language, env.intent or 'auto')
      elseif env.status == 'off' then
        text = ('%s off'):format(language)
      elseif env.status == 'not_detected' then
        text = ('%s not detected'):format(language)
      elseif env.status == 'error' or env.status == 'invalid' then
        text = ('%s invalid'):format(language)
      end
      if text then
        parts[#parts + 1] = text
      end
    end
  end
  if #parts == 0 then
    return nil
  end
  return ('devenv: %s (%s)'):format(table.concat(parts, '; '), snapshot.dest or '?')
end

---Full status lines for :SshDevDevenv.
---@param snapshot table|nil
---@param opts table|nil { control = table|nil, workspace = string|nil,
---   store = table|nil }
---@return string[]
function M.status_lines(snapshot, opts)
  opts = opts or {}
  local lines = {}
  local workspace = opts.workspace or (snapshot and snapshot.workspace) or '?'
  lines[#lines + 1] = ('workspace: %s'):format(workspace)

  if not snapshot then
    local loaded = opts.store or state.store
    if loaded and loaded.corrupt then
      lines[#lines + 1] = ('devenv.json: invalid (%s)'):format(loaded.reason)
    elseif state.load_error then
      lines[#lines + 1] = ('devenv.json: unavailable (%s)'):format(Util.tail(state.load_error, 3))
    else
      lines[#lines + 1] = 'devenv: not resolved (connect to probe the remote workspace)'
    end
    return lines
  end

  for _, language in ipairs(Snapshot.REGISTRY_ORDER) do
    local env = snapshot.environments[language]
    if env then
      local intent = env.intent or 'auto'
      if env.status == 'active' then
        if language == 'python' then
          lines[#lines + 1] = ('python: %s -> %s (source: %s)'):format(
            intent,
            env.venv or '?',
            env.source or '?'
          )
          if env.venv then
            lines[#lines + 1] = ('  VIRTUAL_ENV=%s'):format(env.venv)
          end
          lines[#lines + 1] = ('  PATH prepend: %s'):format(
            env.bin_dir or ((env.venv or '?') .. '/bin')
          )
        else
          lines[#lines + 1] = ('node: %s -> %s (manager: %s)'):format(
            intent,
            env.bin_dir or '?',
            env.manager or 'nvm'
          )
          if env.node_version then
            lines[#lines + 1] = ('  node --version: %s'):format(env.node_version)
          end
          lines[#lines + 1] = ('  PATH prepend: %s'):format(env.bin_dir or '?')
        end
      elseif env.status == 'off' then
        lines[#lines + 1] = ('%s: off'):format(language)
      elseif env.status == 'not_detected' then
        lines[#lines + 1] = ('%s: %s -> not detected'):format(language, intent)
      elseif env.status == 'error' then
        lines[#lines + 1] = ('%s: %s -> error: %s'):format(language, intent, env.error or '?')
      elseif env.status == 'invalid' then
        lines[#lines + 1] = ('%s: invalid persisted intent'):format(language)
      end
    end
  end

  for _, warning in ipairs(snapshot.warnings or {}) do
    lines[#lines + 1] = ('warning: %s'):format(warning)
  end

  if snapshot.applied == true then
    lines[#lines + 1] = 'server: applied at attach; restart existing LSPs/terminals after changes'
  elseif snapshot.applied == false then
    lines[#lines + 1] = 'server: not updated — reconnect to apply (persisted intent is unchanged)'
  elseif opts.control then
    lines[#lines + 1] = 'server: applying the snapshot to the running server'
  else
    lines[#lines + 1] = 'server: applies on the next attach; existing LSPs/terminals need a restart'
  end
  return lines
end

---Parse `:SshDevDevenv` raw arguments.
---@param args string|nil
---@return table? opts { action, language, value }
---@return string? err
function M.parse_command(args)
  local raw = vim.trim(args or '')
  if raw == '' then
    return { action = 'status' }
  end
  local first, rest = raw:match('^(%S+)%s*(.*)$')
  rest = vim.trim(rest or '')
  if first == 'auto' and rest == '' then
    return { action = 'refresh' }
  end
  if first == 'status' and rest == '' then
    return { action = 'status' }
  end
  if first ~= 'python' and first ~= 'node' then
    return nil, 'expected "python", "node", "auto" or "status"'
  end
  if rest == '' then
    return { action = 'status', language = first }
  end
  if rest == 'status' then
    return { action = 'status', language = first }
  end
  if rest == 'auto' then
    return { action = 'auto', language = first }
  end
  if rest == 'off' then
    return { action = 'off', language = first }
  end
  if rest:match('^auto%s') or rest:match('^off%s') then
    return nil, ('unexpected arguments after "%s %s"'):format(first, rest:match('^(%S+)'))
  end
  return { action = 'set', language = first, value = rest }
end

---Perform one explicit selection transaction.
---
---Resolve first, persist second, replace the active snapshot third, push last.
---A failed explicit resolution changes neither devenv.json nor the active
---snapshot; a successful persistence with a failed push is reported as
---deferred and replayed on the next attach.
---@param ctx table { cfg, parsed, layout, control?, runner? }
---@param req table { action, language?, value? }
---@return table? snapshot
---@return string? err
function M.select(ctx, req)
  -- Selections are serialized: a command issued while another one is still
  -- probing must wait instead of interleaving (otherwise two independent
  -- language changes could discard each other through the generation guard).
  -- Direct calls from the same coroutine (tests, nested helpers) proceed.
  local owner = coroutine.running() or 'main'
  while (state.pending or 0) > 0 and state.pending_owner ~= owner do
    if not coroutine.running() then
      break
    end
    Proc.sleep(20)
  end
  local runner = ctx.runner or Remote.runner(ctx.cfg, ctx.parsed)
  -- Claim the newest operation up front. If a newer selection starts while
  -- this one is still probing, this (older) result must be discarded instead
  -- of invalidating the newer one -- last writer wins.
  local gen = state.generation + 1
  state.generation = gen
  state.pending = (state.pending or 0) + 1
  state.pending_owner = state.pending_owner or owner
  local function finish(snapshot, err)
    state.pending = math.max(0, (state.pending or 1) - 1)
    if state.pending == 0 then
      state.pending_owner = nil
    end
    return snapshot, err
  end
  local fetch_ctx = {
    cfg = ctx.cfg,
    parsed = ctx.parsed,
    workspace_profile = ctx.layout.workspace_profile,
    runner = runner,
  }
  local content, ferr = Store.fetch(fetch_ctx)
  if ferr then
    return finish(nil, ferr)
  end
  local loaded = Store.parse(content, content ~= nil)
  if loaded.corrupt then
    return finish(
      nil,
      ('devenv.json is unusable (%s); fix or remove it before selecting an environment'):format(
        loaded.reason
      )
    )
  end

  local raw = Store.copy_raw(loaded.raw)
  local language = req.language
  if req.action == 'auto' then
    raw = Store.remove_language(raw, language)
  elseif req.action == 'off' then
    raw = Store.set_language(raw, language, { mode = 'off' })
  elseif req.action == 'set' then
    local adapter = M.adapters[language]
    local intent, perr = adapter.parse_value(req.value)
    if not intent then
      return finish(nil, perr)
    end
    local entry = intent.mode == 'path' and { mode = 'path', path = intent.path }
      or { mode = 'version', version = intent.version }
    raw = Store.set_language(raw, language, entry)
  elseif req.action ~= 'refresh' then
    return finish(nil, ('unsupported devenv action: %s'):format(tostring(req.action)))
  end

  local candidate = Store.validate(raw, true)
  if candidate.corrupt then
    return finish(nil, candidate.reason)
  end
  local resolve_ctx = {
    cfg = ctx.cfg,
    parsed = ctx.parsed,
    layout = ctx.layout,
    workspace = ctx.layout.workspace,
    workspace_profile = ctx.layout.workspace_profile,
    workspace_profile_key = ctx.layout.workspace_profile_key,
    remote_root = ctx.layout.root,
    home = ctx.layout.home,
    invalid = candidate.invalid or {},
    runner = runner,
  }
  local snapshot, rerr, warnings =
    resolve_intents(resolve_ctx, candidate.intents, { strict = true })
  if not snapshot then
    return finish(nil, rerr)
  end
  if gen ~= state.generation then
    return finish(nil, nil) -- a newer connect/selection superseded this one
  end
  for _, warning in ipairs(warnings or {}) do
    Util.notify(warning, vim.log.levels.WARN)
  end

  -- `refresh` re-runs detection for the persisted intent; it must not write
  -- the file (in particular it must not create devenv.json for an automatic
  -- workspace).
  if req.action ~= 'refresh' then
    local persist_ctx = {
      cfg = ctx.cfg,
      parsed = ctx.parsed,
      workspace_profile = ctx.layout.workspace_profile,
      workspace_profile_key = ctx.layout.workspace_profile_key,
      remote_root = ctx.layout.root,
      runner = runner,
    }
    local pok, perr = Store.persist(persist_ctx, raw)
    if not pok then
      return finish(nil, perr)
    end
    if gen ~= state.generation then
      return finish(nil, nil)
    end
  end

  state.dest = Util.format_dest(ctx.parsed)
  state.workspace_profile = ctx.layout.workspace_profile
  state.store = candidate
  state.intents = candidate.intents
  state.snapshot = snapshot
  state.load_error = nil

  local pushed = M.push({ control = ctx.control, snapshot = snapshot })
  local refresh = req.action == 'refresh'
  local what
  if refresh then
    what = 'development environment re-detected'
  else
    what = ('%s %s selected'):format(
      language or 'devenv',
      Store.describe_intent(language and candidate.intents[language] or nil)
    )
  end
  if pushed then
    Util.notify(
      ('%s — applied to the running server; restart existing LSPs/terminals to pick it up'):format(
        what
      )
    )
  elseif ctx.control then
    if refresh then
      Util.notify(
        ('%s — the running server could not be reached; reconnect to apply it'):format(what),
        vim.log.levels.WARN
      )
    else
      Util.notify(
        (
          '%s — saved, but the running server could not be reached; it applies on the '
          .. 'next :SshDevAttach/:SshDevConnect'
        ):format(what),
        vim.log.levels.WARN
      )
    end
  elseif refresh then
    Util.notify(('%s — it applies on the next :SshDevConnect/:SshDevAttach'):format(what))
  else
    Util.notify(('%s — saved; it applies on the next :SshDevConnect/:SshDevAttach'):format(what))
  end
  return finish(snapshot, nil)
end

---Introspection for tests.
function M._state()
  return {
    generation = state.generation,
    pending = state.pending,
    dest = state.dest,
    workspace_profile = state.workspace_profile,
    store = vim.deepcopy(state.store),
    intents = vim.deepcopy(state.intents),
    snapshot = vim.deepcopy(state.snapshot),
    load_error = state.load_error,
  }
end

return M
