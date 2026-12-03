--- Clean remote execution boundary for DevEnv probes.
---
--- DevEnv resolution must NOT see a previous DevEnv snapshot: an old venv on
--- PATH could make a manager look installed, or hide the fact that the
--- declared Node version is missing. `Ssh.run_script_clean` keeps the normal
--- authentication, timeouts, net proxy and env.txt behavior but omits the
--- DevEnv prologue. Adapters never construct SSH argv themselves.

local Ssh = require('sshdev.ssh')
local Util = require('sshdev.util')

local M = {}

---@param cfg table
---@param parsed table
---@return fun(script: string, opts: table|nil): table
function M.runner(cfg, parsed)
  return function(script, opts)
    opts = opts or {}
    return Ssh.run_script_clean(cfg, parsed, script, {
      timeout = opts.timeout or cfg.timeouts.ssh,
      label = opts.label or 'ssh',
    })
  end
end

---Turn a failed clean probe into a user-facing error.
---@param res table
---@param parsed table
---@param what string
---@return string? err
function M.transport_error(res, parsed, what)
  if res.code == 0 then
    return nil
  end
  return ('%s on %s failed (exit %s):\n%s'):format(
    what,
    parsed.dest,
    tostring(res.code),
    Util.tail(res.stderr ~= '' and res.stderr or res.stdout, 8)
  )
end

return M
