--- Python adapter: `<workspace>/.venv` auto-detection and explicit venv paths.
---
--- Auto-detection is read-only: it never creates a venv, installs packages or
--- runs project activation scripts. A broken auto venv is a non-fatal miss; a
--- broken EXPLICIT venv is an error.

local Scripts = require('sshdev.remote_scripts')
local Util = require('sshdev.util')

local M = {
  name = 'python',
}

---Reject the path shapes the remote transport cannot carry safely.
---@param path any
---@return boolean ok
---@return string? err
function M.validate_path(path)
  if type(path) ~= 'string' or path == '' then
    return false, 'a venv path must be a non-empty string'
  end
  if path:find("['\t\r\n]") or path:find('\0', 1, true) then
    return false, 'a venv path must not contain quotes, tabs, newlines or NUL'
  end
  for segment in path:gmatch('[^/]+') do
    if segment == '..' then
      return false, 'a venv path must not contain ".." segments'
    end
  end
  if path:sub(1, 1) == '~' and path ~= '~' and path:sub(1, 2) ~= '~/' then
    return false, 'a venv path must be absolute, "~/..." or relative to the workspace'
  end
  if path:sub(1, 1) ~= '/' and path:sub(1, 1) ~= '~' then
    -- workspace-relative (".venv", "tools/py")
    return true, nil
  end
  return true, nil
end

---Parse the value of `:SshDevDevenv python <value>`.
---@param value string
---@return table? intent
---@return string? err
function M.parse_value(value)
  local ok, err = M.validate_path(value)
  if not ok then
    return nil, err
  end
  return { mode = 'path', path = value }, nil
end

---Resolve an intent (or automatic detection when nil).
---@param ctx table
---@param intent table|nil
---@return table? delta
---@return string? err
---@return table? resolution
function M.resolve(ctx, intent)
  local explicit = intent ~= nil
  local venv = ctx.workspace .. '/.venv'
  local source = '.venv'
  if explicit then
    local path = intent.path
    if path:sub(1, 1) == '/' then
      venv = path
    elseif path:sub(1, 2) == '~/' then
      venv = Util.join_remote(ctx.home, path:sub(3))
    elseif path == '~' then
      venv = ctx.home
    else
      venv = Util.join_remote(ctx.workspace, path)
    end
    venv = venv:gsub('/+$', '')
    if venv == '' then
      venv = '/'
    end
    source = path
  end

  local script = Util.render(Scripts.python_probe, {
    PY_MODE = explicit and 'explicit' or 'auto',
    PY_WS = Util.shsafe(ctx.workspace, 'workspace'),
    PY_VENV = Util.shsafe(venv, 'venv path'),
  })
  local res = ctx.runner(script, { label = 'devenv' })
  if res.code ~= 0 then
    return nil,
      ('probing the Python venv on %s failed (exit %s):\n%s'):format(
        ctx.parsed.dest,
        tostring(res.code),
        Util.tail(res.stderr ~= '' and res.stderr or res.stdout, 8)
      )
  end
  local kv = Util.parse_keyvals(res.stdout)
  if kv.PYTHON == 'ok' then
    local bin_dir = venv .. '/bin'
    return {
      env = { VIRTUAL_ENV = venv },
      unset = { PYTHONHOME = true },
      path_prepend = { bin_dir },
    },
      nil,
      {
        status = 'active',
        venv = venv,
        bin_dir = bin_dir,
        source = source,
        version = kv.VERSION,
      }
  end
  if kv.PYTHON == 'absent' then
    return nil, nil, { status = 'not_detected' }
  end

  local reason = kv.ERROR or 'unexpected-probe-result'
  if explicit then
    return nil,
      (
        'the selected Python venv %s is not usable (%s); '
        .. 'a venv needs pyvenv.cfg and an executable bin/python'
      ):format(venv, reason)
  end
  return nil,
    nil,
    {
      status = 'invalid',
      warning = ('%s/.venv exists but is not a usable Python venv (%s); Python was not activated'):format(
        ctx.workspace,
        reason
      ),
    }
end

return M
