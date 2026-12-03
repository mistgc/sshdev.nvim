--- Persisted DevEnv intent (`<workspace-profile>/devenv.json`).
---
--- The file stores INTENT, never resolved installation paths:
---
---   { "version": 1, "python": { "mode": "path", "path": ".venv" },
---     "node": { "mode": "version", "version": "20.18.1" } }
---
--- Missing files and `{}` are fully automatic. `auto` is the absence of a
--- language entry. Invalid JSON, unsupported versions, wrong types and invalid
--- paths/versions are reported and preserve the user's file; an explicit
--- change refuses to overwrite a file it cannot understand.

local Scripts = require('sshdev.remote_scripts')
local Ssh = require('sshdev.ssh')
local Util = require('sshdev.util')

local M = {}

local uv = vim.uv or vim.loop

local LANGS = { 'python', 'node' }
local KNOWN_TOP = { version = true, python = true, node = true }

local function is_list(t)
  local islist = vim.islist or vim.tbl_islist
  return islist(t) == true
end

---@return table raw
function M.empty_raw()
  return { version = 1 }
end

---@param raw table
---@return table
function M.copy_raw(raw)
  return vim.deepcopy(raw or M.empty_raw())
end

---Parse + validate one language entry.
---@param language string
---@param entry table
---@return table? intent
---@return string? err
local function parse_entry(language, entry)
  if type(entry) ~= 'table' or is_list(entry) then
    return nil, 'the language entry must be an object'
  end
  local mode = entry.mode
  if mode == 'off' then
    return { mode = 'off' }, nil
  end
  if language == 'python' then
    local Python = require('sshdev.devenv.python')
    if mode == 'path' then
      return Python.parse_value(entry.path)
    end
    if mode == 'auto' then
      return nil, 'mode "auto" is not stored; remove the entry for automatic detection'
    end
    return nil, 'python mode must be "path" or "off"'
  end
  if language == 'node' then
    local Node = require('sshdev.devenv.node')
    if mode == 'version' then
      return Node.parse_value(entry.version)
    end
    if mode == 'auto' then
      return nil, 'mode "auto" is not stored; remove the entry for automatic detection'
    end
    return nil, 'node mode must be "version" or "off"'
  end
  return nil, 'unknown language'
end

---Validate a decoded object.
---@param decoded table
---@param exists boolean
---@return table state
function M.validate(decoded, exists)
  local warnings = {}
  local intents, invalid = {}, {}

  local version = decoded.version
  if version == nil then
    if next(decoded) ~= nil then
      warnings[#warnings + 1] = 'devenv.json has no "version"; assuming schema version 1'
    end
  elseif version ~= 1 then
    return {
      exists = exists,
      corrupt = true,
      reason = ('unsupported devenv.json schema version %s (expected 1)'):format(tostring(version)),
      raw = nil,
      intents = {},
      invalid = {},
      warnings = warnings,
    }
  end

  for key in pairs(decoded) do
    if not KNOWN_TOP[key] then
      warnings[#warnings + 1] = ('unknown devenv.json key %q was ignored and preserved'):format(
        tostring(key)
      )
    end
  end

  for _, language in ipairs(LANGS) do
    local entry = decoded[language]
    if entry ~= nil then
      if type(entry) == 'table' and not is_list(entry) then
        for key in pairs(entry) do
          if key ~= 'mode' and key ~= 'path' and key ~= 'version' then
            warnings[#warnings + 1] = ('unknown devenv.json key "%s.%s" was ignored and preserved'):format(
              language,
              tostring(key)
            )
          end
        end
      end
      local intent, err = parse_entry(language, entry)
      if intent then
        intents[language] = intent
      else
        invalid[language] = err or 'invalid entry'
        warnings[#warnings + 1] = ('devenv.json entry "%s" is invalid: %s'):format(
          language,
          invalid[language]
        )
      end
    end
  end

  return {
    exists = exists,
    corrupt = false,
    raw = decoded,
    intents = intents,
    invalid = invalid,
    warnings = warnings,
  }
end

---Parse fetched file content. `nil`/empty means a missing file (automatic).
---@param text string|nil
---@param exists boolean|nil
---@return table state
function M.parse(text, exists)
  if text == nil or vim.trim(text) == '' then
    return M.validate(M.empty_raw(), exists or false)
  end
  local ok, decoded = pcall(vim.json.decode, text)
  if not ok then
    return {
      exists = exists ~= false,
      corrupt = true,
      reason = 'devenv.json is not valid JSON: ' .. tostring(decoded),
      raw = nil,
      intents = {},
      invalid = {},
      warnings = {},
    }
  end
  if type(decoded) ~= 'table' or is_list(decoded) then
    return {
      exists = exists ~= false,
      corrupt = true,
      reason = 'devenv.json must contain a JSON object',
      raw = nil,
      intents = {},
      invalid = {},
      warnings = {},
    }
  end
  return M.validate(decoded, exists ~= false)
end

---Fetch the remote intent file with the CLEAN runner.
---@param ctx table { cfg, parsed, workspace_profile, runner }
---@return string? content nil when the file is absent
---@return string? err
function M.fetch(ctx)
  local token = tostring(Util.staging_token()):gsub('%W', ''):sub(1, 24)
  local script = Util.render(Scripts.devenv_fetch, {
    WS_PROFILE = Util.shsafe(ctx.workspace_profile, 'workspace profile dir'),
    TOKEN = Util.shsafe(token, 'fetch token'),
  })
  local res = ctx.runner(script, { label = 'devenv' })
  if res.code ~= 0 then
    return nil,
      ('reading devenv.json on %s failed (exit %s):\n%s'):format(
        ctx.parsed.dest,
        tostring(res.code),
        Util.tail(res.stderr ~= '' and res.stderr or res.stdout, 8)
      )
  end
  local kv = Util.parse_keyvals(res.stdout)
  if kv.FILE ~= 'yes' then
    return nil, nil
  end
  local content = Util.extract_marked(res.stdout, token)
  if content == nil then
    return nil, 'the remote devenv.json reply was malformed (missing content markers)'
  end
  return content, nil
end

---Local mirror directory (used as the upload staging directory).
---@param ws_key string
---@return string
function M.local_path(ws_key)
  local key = tostring(ws_key or '')
  if key == '' or key:find('[/\\]') then
    error('sshdev: invalid workspace profile key for the local devenv mirror: ' .. key, 0)
  end
  return Util.fs_join(
    vim.fs.normalize(vim.fn.stdpath('cache')),
    'sshdev',
    'devenv',
    key,
    'devenv.json'
  )
end

local function write_local(path, content)
  local fd, err = uv.fs_open(path, 'w', 384)
  if not fd then
    return nil, err
  end
  uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  uv.fs_chmod(path, 384)
  return true, nil
end

---Persist intent atomically: upload a temp file, chmod 0600, rename.
---
---A failed upload never changes the remote file or the active snapshot.
---@param ctx table { cfg, parsed, workspace_profile, workspace_profile_key,
---   remote_root, runner }
---@param raw table decoded JSON object to write
---@return boolean? ok
---@return string? err
function M.persist(ctx, raw)
  local encoded = vim.json.encode(raw)
  local local_path = M.local_path(ctx.workspace_profile_key)
  Util.mkdir_p(vim.fs.dirname(local_path))
  local wok, werr = write_local(local_path, encoded .. '\n')
  if not wok then
    return nil, ('cannot stage devenv.json locally: %s'):format(tostring(werr))
  end

  local prep = Util.render(Scripts.devenv_prepare, {
    ROOT = Util.shsafe(ctx.remote_root, 'remote root'),
    WS_PROFILE = Util.shsafe(ctx.workspace_profile, 'workspace profile dir'),
  })
  local pres = ctx.runner(prep, { label = 'devenv' })
  if pres.code ~= 0 or not pres.stdout:find('SSHDEV:DEVENV_DIR=ok', 1, true) then
    return nil,
      ('preparing the DevEnv directory %s failed (exit %s):\n%s'):format(
        ctx.workspace_profile,
        tostring(pres.code),
        Util.tail(pres.stderr .. pres.stdout, 8)
      )
  end

  local token = tostring(Util.staging_token()):gsub('%W', ''):sub(1, 16)
  local filename = 'devenv.json.tmp-' .. token
  local remote_tmp = Util.join_remote(ctx.workspace_profile, filename)
  local remote_file = Util.join_remote(ctx.workspace_profile, 'devenv.json')
  local up = Ssh.upload_file(
    ctx.cfg,
    ctx.parsed,
    vim.fs.dirname(local_path),
    'devenv.json',
    remote_tmp,
    ctx.cfg.timeouts.ssh
  )
  if up.code ~= 0 then
    return nil,
      ('uploading devenv.json to %s failed (exit %s):\n%s'):format(
        ctx.parsed.dest,
        tostring(up.code),
        Util.tail(up.stderr, 6)
      )
  end

  local script = Util.render(Scripts.devenv_store, {
    ROOT = Util.shsafe(ctx.remote_root, 'remote root'),
    WS_PROFILE = Util.shsafe(ctx.workspace_profile, 'workspace profile dir'),
    DEVENV_TMP = Util.shsafe(remote_tmp, 'temporary devenv path'),
    DEVENV_FILE = Util.shsafe(remote_file, 'devenv path'),
  })
  local res = ctx.runner(script, { label = 'devenv' })
  if res.code ~= 0 or not res.stdout:find('SSHDEV:DEVENV=ok', 1, true) then
    return nil,
      ('installing devenv.json on %s failed (exit %s):\n%s'):format(
        ctx.parsed.dest,
        tostring(res.code),
        Util.tail(res.stderr .. res.stdout, 8)
      )
  end
  return true, nil
end

---Human-readable requested intent.
---@param intent table|nil
---@return string
function M.describe_intent(intent)
  if not intent then
    return 'auto'
  end
  if intent.mode == 'off' then
    return 'off'
  end
  if intent.mode == 'path' then
    return intent.path
  end
  if intent.mode == 'version' then
    return intent.version
  end
  return 'invalid'
end

---Remove one language from a raw intent object, preserving everything else.
---@param raw table
---@param language string
---@return table
function M.remove_language(raw, language)
  local candidate = M.copy_raw(raw)
  candidate[language] = nil
  if candidate.version == nil then
    candidate.version = 1
  end
  return candidate
end

---Set one language entry in a raw intent object.
---@param raw table
---@param language string
---@param entry table
---@return table
function M.set_language(raw, language, entry)
  local candidate = M.copy_raw(raw)
  candidate[language] = entry
  if candidate.version == nil then
    candidate.version = 1
  end
  return candidate
end

return M
