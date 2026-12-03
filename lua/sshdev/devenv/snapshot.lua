--- Resolved DevEnv snapshots: delta merging, PATH composition and rendering.
---
--- A snapshot is a pure value assembled from the deltas returned by the
--- adapters. It never owns a process by itself: `init.lua` makes it active and
--- `remote.lua` / |sshdev.ssh| render it into the start script and the running
--- server.

local Util = require('sshdev.util')

local M = {}

---Fixed registry order for env/unset merging and status output.
M.REGISTRY_ORDER = { 'python', 'node' }

---Fixed PATH precedence. Node comes first, then Python; the order is explicit
---so `pairs()` cannot make the remote PATH depend on table iteration.
M.PATH_ORDER = { 'node', 'python' }

local function valid_key(key)
  return type(key) == 'string' and key:match('^[A-Za-z_][A-Za-z0-9_]*$') ~= nil
end

---True for a POSIX-absolute path without control characters.
---@param path any
---@return boolean
function M.is_abs_path(path)
  return type(path) == 'string'
    and path ~= ''
    and path:sub(1, 1) == '/'
    and path:find('%z') == nil
    and path:find('[\r\n\t]') == nil
end

---Validate an adapter-owned path entry.
---@param path any
---@param what string|nil
---@return boolean ok
---@return string? err
function M.validate_abs_path(path, what)
  if not M.is_abs_path(path) then
    return false,
      ('%s must be an absolute remote path without control characters'):format(what or 'path')
  end
  if path:find("'", 1, true) then
    return false, ('%s must not contain a single quote'):format(what or 'path')
  end
  return true, nil
end

local function sorted_keys(map)
  local keys = vim.tbl_keys(map or {})
  table.sort(keys)
  return keys
end

---Compose adapter deltas into one deterministic snapshot.
---
---@param opts table {
---   parsed, layout,
---   results = table<string, table> adapter resolution results,
---   warnings = string[],
--- }
---@return table? snapshot
---@return string? err
function M.compose(opts)
  local parsed = opts.parsed
  local layout = opts.layout
  local results = opts.results or {}
  local env, unset = {}, {}
  local owner = {} -- env key -> adapter that set it

  for _, name in ipairs(M.REGISTRY_ORDER) do
    local result = results[name]
    local delta = result and result.delta
    if delta then
      for k, v in pairs(delta.env or {}) do
        if not valid_key(k) then
          return nil,
            ('devenv adapter "%s" returned an invalid environment key %q'):format(name, tostring(k))
        end
        if type(v) ~= 'string' or v:find('\0', 1, true) then
          return nil, ('devenv adapter "%s" returned an invalid value for %s'):format(name, k)
        end
        if unset[k] then
          return nil, ('devenv adapters disagree about %s (set and unset)'):format(k)
        end
        if env[k] ~= nil and env[k] ~= v then
          return nil,
            ('devenv adapters "%s" and "%s" set %s to different values'):format(
              owner[k] or '?',
              name,
              k
            )
        end
        env[k] = v
        owner[k] = owner[k] or name
      end
      for k in pairs(delta.unset or {}) do
        if not valid_key(k) then
          return nil,
            ('devenv adapter "%s" returned an invalid unset key %q'):format(name, tostring(k))
        end
        if env[k] ~= nil then
          return nil, ('devenv adapters disagree about %s (set and unset)'):format(k)
        end
        unset[k] = true
      end
    end
  end

  local path, seen_path = {}, {}
  for _, name in ipairs(M.PATH_ORDER) do
    local result = results[name]
    local delta = result and result.delta
    for _, dir in ipairs(delta and delta.path_prepend or {}) do
      local ok, perr = M.validate_abs_path(dir, ('devenv "%s" PATH entry'):format(name))
      if not ok then
        return nil, perr
      end
      if not seen_path[dir] then
        seen_path[dir] = true
        path[#path + 1] = dir
      end
    end
  end

  local environments = {}
  for _, name in ipairs(M.REGISTRY_ORDER) do
    local result = results[name]
    if result then
      local info = vim.deepcopy(result.info or {})
      info.intent = result.intent or 'auto'
      info.status = result.status or 'inactive'
      if result.warning then
        info.warning = result.warning
      end
      environments[name] = info
    end
  end

  local snapshot = {
    dest = parsed and Util.format_dest(parsed) or nil,
    workspace = layout and layout.workspace or nil,
    workspace_profile = layout and layout.workspace_profile or nil,
    workspace_profile_key = layout and layout.workspace_profile_key or nil,
    env = env,
    unset = unset,
    path_prepend = path,
    environments = environments,
    warnings = vim.deepcopy(opts.warnings or {}),
  }
  snapshot.manifest_json = M.manifest_json(snapshot)
  return snapshot
end

---Non-secret ownership manifest exported by the start script.
---
---Only key NAMES and PATH entries are recorded (never values or credentials),
---so a client attaching to a server started before DevEnv can remove exactly
---what the start script exported.
---@param snapshot table
---@return string json
function M.manifest_json(snapshot)
  local manifest = {
    env = sorted_keys(snapshot.env),
    unset = sorted_keys(snapshot.unset),
    path = vim.deepcopy(snapshot.path_prepend or {}),
  }
  return vim.json.encode(manifest)
end

---POSIX sh fragment for the remote script prologue and the nvim start.
---
---Exports sorted env keys, unsets adapter-owned keys, and puts the DevEnv PATH
---entries in front of the existing PATH exactly once (existing occurrences of
---the same directory are removed from the base, so DevEnv has the highest
---priority without duplicates).
---@param snapshot table|nil
---@return string fragment
function M.render_shell(snapshot)
  if not snapshot then
    return ''
  end
  local env_keys = sorted_keys(snapshot.env)
  local unset_keys = sorted_keys(snapshot.unset)
  local dirs = snapshot.path_prepend or {}
  if #env_keys == 0 and #unset_keys == 0 and #dirs == 0 then
    return ''
  end

  local lines = { '# sshdev: development environment (devenv.json)' }
  for _, key in ipairs(env_keys) do
    lines[#lines + 1] = ('export %s=%s'):format(key, Util.shquote(snapshot.env[key]))
  end
  for _, key in ipairs(unset_keys) do
    lines[#lines + 1] = ('unset %s'):format(key)
  end

  if #dirs > 0 then
    local words = {}
    for _, dir in ipairs(dirs) do
      words[#words + 1] = Util.shquote(dir)
    end
    local dir_words = table.concat(words, ' ')
    lines[#lines + 1] = "_sshdev_devenv_add=''"
    lines[#lines + 1] = ('for _sshdev_devenv_dir in %s; do'):format(dir_words)
    lines[#lines + 1] = '  if [ -d "$_sshdev_devenv_dir" ]; then'
    lines[#lines + 1] = '    _sshdev_devenv_add="$_sshdev_devenv_add$_sshdev_devenv_dir:"'
    lines[#lines + 1] = '  fi'
    lines[#lines + 1] = 'done'
    lines[#lines + 1] = 'if [ -n "$_sshdev_devenv_add" ]; then'
    lines[#lines + 1] = "  _sshdev_devenv_rest=''"
    lines[#lines + 1] = '  _sshdev_devenv_first=1'
    lines[#lines + 1] = '  _sshdev_devenv_old=$PATH'
    lines[#lines + 1] = '  while [ -n "$_sshdev_devenv_old" ]; do'
    lines[#lines + 1] = '    case "$_sshdev_devenv_old" in'
    lines[#lines + 1] =
      '      *:*) _sshdev_devenv_part=${_sshdev_devenv_old%%:*}; _sshdev_devenv_old=${_sshdev_devenv_old#*:} ;;'
    lines[#lines + 1] = "      *) _sshdev_devenv_part=$_sshdev_devenv_old; _sshdev_devenv_old='' ;;"
    lines[#lines + 1] = '    esac'
    lines[#lines + 1] = '    _sshdev_devenv_keep=1'
    lines[#lines + 1] = ('    for _sshdev_devenv_dir in %s; do'):format(dir_words)
    lines[#lines + 1] =
      '      if [ "$_sshdev_devenv_part" = "$_sshdev_devenv_dir" ]; then _sshdev_devenv_keep=\'\'; fi'
    lines[#lines + 1] = '    done'
    lines[#lines + 1] = '    if [ -n "$_sshdev_devenv_keep" ]; then'
    lines[#lines + 1] = '      if [ "$_sshdev_devenv_first" = 1 ]; then'
    lines[#lines + 1] = '        _sshdev_devenv_rest="$_sshdev_devenv_part"; _sshdev_devenv_first=0'
    lines[#lines + 1] = '      else'
    lines[#lines + 1] = '        _sshdev_devenv_rest="$_sshdev_devenv_rest:$_sshdev_devenv_part"'
    lines[#lines + 1] = '      fi'
    lines[#lines + 1] = '    fi'
    lines[#lines + 1] = '  done'
    lines[#lines + 1] = '  PATH="$_sshdev_devenv_add$_sshdev_devenv_rest"'
    lines[#lines + 1] = 'fi'
    lines[#lines + 1] =
      'unset _sshdev_devenv_dir _sshdev_devenv_add _sshdev_devenv_rest _sshdev_devenv_first _sshdev_devenv_old _sshdev_devenv_part _sshdev_devenv_keep'
    lines[#lines + 1] = 'export PATH'
  end
  return table.concat(lines, '\n') .. '\n'
end

---Lua chunk run on the RUNNING remote server through the control channel.
---
---Self-contained: the uploaded config may not include sshdev.nvim. The chunk
---removes exactly the PATH entries and variables owned by the previous DevEnv
---snapshot for this workspace profile, applies the new snapshot, and stores it.
---When no previous state exists (a server started before this feature) the
---non-secret ownership manifest exported by the start script is used; it only
---knows names/paths, never values, so variables are unset unconditionally and
---arbitrary pre-existing PATH entries are never guessed at.
M.RUNTIME_CHUNK = [==[
local profile, payload = select(1, ...), select(2, ...)

local function is_list(t)
  if vim.islist then
    return vim.islist(t)
  end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= 'number' then
      return false
    end
    n = n + 1
  end
  return n == #t
end

local all = rawget(_G, 'SSHDEV_DEVENV_APPLIED')
if type(all) ~= 'table' then
  all = {}
  rawset(_G, 'SSHDEV_DEVENV_APPLIED', all)
end

local prev = all[profile]
local prev_env = {}
local prev_path = {}
if type(prev) == 'table' then
  prev_env = type(prev.env) == 'table' and prev.env or {}
  prev_path = type(prev.path) == 'table' and prev.path or {}
else
  local raw = vim.env.SSHDEV_DEVENV_MANIFEST
  if type(raw) == 'string' and raw ~= '' then
    local ok, manifest = pcall(vim.json.decode, raw)
    if ok and type(manifest) == 'table' then
      prev_path = type(manifest.path) == 'table' and manifest.path or {}
      if type(manifest.env) == 'table' then
        if is_list(manifest.env) then
          for _, key in ipairs(manifest.env) do
            prev_env[key] = true
          end
        else
          prev_env = manifest.env
        end
      end
    end
  end
end

for key, value in pairs(prev_env) do
  if value == true or vim.env[key] == tostring(value) then
    pcall(function()
      vim.env[key] = nil
    end)
  end
end

for key in pairs(payload.unset or {}) do
  pcall(function()
    vim.env[key] = nil
  end)
end
for key, value in pairs(payload.env or {}) do
  pcall(function()
    vim.env[key] = value
  end)
end

local new_path = payload.path or {}
if #prev_path > 0 or #new_path > 0 then
  local parts = {}
  if type(vim.env.PATH) == 'string' and vim.env.PATH ~= '' then
    local rest = vim.env.PATH
    while true do
      local colon = rest:find(':', 1, true)
      if colon then
        parts[#parts + 1] = rest:sub(1, colon - 1)
        rest = rest:sub(colon + 1)
      else
        parts[#parts + 1] = rest
        break
      end
    end
  end

  local owned = {}
  for _, dir in ipairs(prev_path) do
    owned[dir] = (owned[dir] or 0) + 1
  end
  local kept = {}
  for _, part in ipairs(parts) do
    if owned[part] and owned[part] > 0 then
      owned[part] = owned[part] - 1
    else
      kept[#kept + 1] = part
    end
  end

  local new_set = {}
  for _, dir in ipairs(new_path) do
    new_set[dir] = true
  end
  local base = {}
  for _, part in ipairs(kept) do
    if not new_set[part] then
      base[#base + 1] = part
    end
  end
  local out = {}
  for _, dir in ipairs(new_path) do
    out[#out + 1] = dir
  end
  for _, part in ipairs(base) do
    out[#out + 1] = part
  end
  vim.env.PATH = table.concat(out, ':')
end

all[profile] = { env = payload.env or {}, unset = payload.unset or {}, path = new_path }
]==]

return M
