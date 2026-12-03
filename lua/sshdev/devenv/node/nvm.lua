--- nvm adapter: discover an existing installation and resolve an exact version.
---
--- `nvm` is a shell function, not a binary this non-interactive ssh shell can
--- call. Resolution therefore looks at `$NVM_DIR/versions/node` and
--- `$HOME/.nvm/versions/node` directly. Nothing is sourced and no version is
--- installed or downloaded.

local Scripts = require('sshdev.remote_scripts')
local Util = require('sshdev.util')

local M = {
  name = 'nvm',
}

---Resolve an exact installed version.
---@param ctx table
---@param version string
---@return table? result { manager, version, bin_dir, node, node_version }
---@return string? err
---@return string? reason
function M.resolve(ctx, version)
  local script = Util.render(Scripts.node_resolve, {
    NODE_VERSION = Util.shsafe(version, 'node version'),
    HOME_DIR = Util.shsafe(ctx.home, 'remote home'),
  })
  local res = ctx.runner(script, { label = 'devenv' })
  if res.code ~= 0 then
    return nil,
      ('resolving Node %s on %s failed (exit %s):\n%s'):format(
        version,
        ctx.parsed.dest,
        tostring(res.code),
        Util.tail(res.stderr ~= '' and res.stderr or res.stdout, 8)
      )
  end
  local kv = Util.parse_keyvals(res.stdout)
  if kv.ERROR == 'no-manager' then
    return nil,
      nil,
      (
        'nvm is not installed under $NVM_DIR or $HOME/.nvm on %s; '
        .. 'sshdev does not install Node managers'
      ):format(ctx.parsed.dest)
  end
  if kv.ERROR == 'not-installed' then
    return nil,
      nil,
      ('Node %s is not installed in nvm on %s; sshdev does not install runtimes'):format(
        version,
        ctx.parsed.dest
      )
  end
  if kv.NODE ~= 'ok' then
    return nil,
      ('the nvm probe on %s returned an unexpected result:\n%s'):format(
        ctx.parsed.dest,
        Util.tail(res.stdout, 8)
      )
  end
  local bin_dir = kv.BIN_DIR or ''
  if bin_dir:sub(1, 1) ~= '/' or bin_dir:find("['\t\r\n]") then
    return nil, ('the nvm probe returned an invalid bin directory: %q'):format(bin_dir)
  end
  return {
    manager = kv.MANAGER or 'nvm',
    version = version,
    bin_dir = bin_dir,
    node = kv.NODE_BIN,
    node_version = kv.NODE_VERSION,
  }
end

return M
