--- Node adapter: read `.nvmrc` / `.node-version`, resolve through nvm.
---
--- Auto-detection reads declaration content over a clean probe (no execution)
--- and resolves only already-installed exact versions. Explicit versions are
--- validated on the client before anything is probed.

local Detect = require('sshdev.devenv.node.detect')
local Nvm = require('sshdev.devenv.node.nvm')
local Scripts = require('sshdev.remote_scripts')
local Util = require('sshdev.util')

local M = {
  name = 'node',
}

---Parse an explicit exact version (`20.18.1` or `v20.18.1`).
---@param value string
---@return table? intent
---@return string? err
function M.parse_value(value)
  if type(value) ~= 'string' or value == '' then
    return nil, 'a Node version must be a non-empty string'
  end
  local version = value:gsub('^v', '')
  if not version:match('^%d+%.%d+%.%d+$') then
    return nil, 'the Node version must be exact X.Y.Z (aliases and ranges are not supported)'
  end
  return { mode = 'version', version = version }, nil
end

---@param ctx table
---@param version string
---@param explicit boolean
---@return table? delta
---@return string? err
---@return table? resolution
local function resolve_version(ctx, version, explicit)
  local found, err, reason = Nvm.resolve(ctx, version)
  if not found then
    if not explicit then
      return nil, nil, { status = 'not_detected', note = reason }
    end
    return nil, err or reason or ('Node %s is not available'):format(version)
  end
  return {
    path_prepend = { found.bin_dir },
  },
    nil,
    {
      status = 'active',
      version = found.version,
      manager = found.manager,
      bin_dir = found.bin_dir,
      node = found.node,
      node_version = found.node_version,
    }
end

---Read the declaration via a clean probe and parse it on the client.
---@param ctx table
---@return string? version
---@return string? source
---@return boolean absent
---@return string? err
local function read_declaration(ctx)
  local token = tostring(Util.staging_token()):gsub('%W', ''):sub(1, 24)
  local script = Util.render(Scripts.node_declaration, {
    NODE_WS = Util.shsafe(ctx.workspace, 'workspace'),
    TOKEN = Util.shsafe(token, 'fetch token'),
  })
  local res = ctx.runner(script, { label = 'devenv' })
  if res.code ~= 0 then
    return nil,
      nil,
      false,
      ('reading the Node declaration on %s failed (exit %s):\n%s'):format(
        ctx.parsed.dest,
        tostring(res.code),
        Util.tail(res.stderr ~= '' and res.stderr or res.stdout, 8)
      )
  end
  local kv = Util.parse_keyvals(res.stdout)
  if kv.DECL == 'none' then
    return nil, nil, true, nil
  end
  local content = Util.extract_marked(res.stdout, token)
  if content == nil then
    return nil, nil, false, 'the Node declaration reply was malformed (missing content markers)'
  end
  local version, derr = Detect.parse(content)
  if not version then
    return nil, nil, false, derr
  end
  return version, kv.DECL, false, nil
end

---Resolve an intent (or automatic detection when nil).
---@param ctx table
---@param intent table|nil
---@return table? delta
---@return string? err
---@return table? resolution
function M.resolve(ctx, intent)
  if intent then
    return resolve_version(ctx, intent.version, true)
  end

  local version, source, absent, derr = read_declaration(ctx)
  if absent then
    return nil, nil, { status = 'not_detected' }
  end
  if not version then
    return nil,
      nil,
      {
        status = 'invalid',
        warning = ('%s is not a usable Node declaration (%s); Node was not activated'):format(
          ctx.workspace,
          derr or 'invalid'
        ),
      }
  end
  local delta, err, resolution = resolve_version(ctx, version, false)
  if resolution then
    resolution.source = source
    resolution.declared_version = version
  end
  return delta, err, resolution
end

return M
