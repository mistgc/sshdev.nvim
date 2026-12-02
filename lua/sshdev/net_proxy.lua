--- Make the net proxy reachable from the remote host (`ssh -R`).
---
--- `setup({ net_proxy = "http://127.0.0.1:7890" })` names the net proxy that runs on
--- THIS machine -- usually a desktop proxy (Clash, mihomo, v2ray, ...) bound
--- to the client's loopback. A loopback address is meaningless on the remote
--- host, so the net proxy has to be carried over the ssh connection:
---
---   client 127.0.0.1:7890  ◄── ssh -R 127.0.0.1:<rport> ─── remote
---                                                          ▲
---                          http_proxy=https://... = http://127.0.0.1:<rport>
---
--- Three modes (`net_proxy_forward`):
---
---   tunnel  the net proxy host is loopback ("auto"), or `net_proxy_forward = true`:
---           a reverse forward exposes it on the remote's loopback and the
---           exported net proxy variables point at 127.0.0.1:<rport>
---   direct  `net_proxy_forward = false`, or a non-loopback proxy host: the URL
---           is used AS-IS on the remote (the remote can reach it itself),
---           which is what sshdev always did
---   off     no `net_proxy` configured
---
--- Where the reverse forward lives (see sshdev.session):
---
---   1. bootstrap (nvim download, plugin install): a detached `ssh -N -R`
---      started BEFORE the first network use
---   2. the session: the forward is handed over to the long-lived tunnel
---      (the UI proxy's, or the plain session tunnel), so a network
---      drop rebuilds the reverse forward together with the UI tunnel
---      instead of leaving the remote pointing at a dead port
---
--- The exported variables reach the remote through |sshdev-ssh|'s
--- script_prologue (every remote script, including the server start) and,
--- for a RUNNING server, through the control channel (|M.push|). The
--- workspace's env.txt is exported AFTER them, so an explicit
--- `http_proxy=...` line there wins.

local Util = require('sshdev.util')

local M = {}

local uv = vim.uv or vim.loop

---Every net proxy variable sshdev may set or clear (both spellings: tools
---disagree about the case).
M.ENV_KEYS = {
  'http_proxy',
  'https_proxy',
  'all_proxy',
  'no_proxy',
  'HTTP_PROXY',
  'HTTPS_PROXY',
  'ALL_PROXY',
  'NO_PROXY',
}

---Schemes ssh can tunnel to a loopback target (plain TCP forwards).
local SCHEMES = { http = true, https = true, socks5 = true, socks5h = true }

---The currently injected net proxy, keyed by destination (same pattern as
---sshdev.env): { dest, rport, url, vars }.
local active = nil

-----------------------------------------------------------------------
-- Pure helpers
-----------------------------------------------------------------------

---Parse a net proxy URL into its parts.
---
---Accepted:  scheme://[user:pass@]host:port[/]   (scheme in |SCHEMES|).
---`loopback` tells whether the host can only be reached from THIS machine,
---i.e. whether the net proxy has to be tunnelled to be usable on the remote.
---@param url string|nil
---@return table? info { scheme, host, port, loopback, userinfo }
---@return string? err
function M.parse_url(url)
  if type(url) ~= 'string' or url == '' then
    return nil, 'must be a URL string like "http://127.0.0.1:7890"'
  end
  -- the URL is embedded in remote shell commands (single quotes): reject
  -- anything that could leave those quotes
  if url:find('[\'"\t\r\n%z]') then
    return nil, 'must not contain quotes, tabs, newlines or NUL'
  end
  local scheme, rest = url:match('^(%a[%w%+%.%-]*)://(.+)$')
  if not scheme then
    return nil, 'must look like "http://host:port" or "socks5://host:port"'
  end
  scheme = scheme:lower()
  if not SCHEMES[scheme] then
    return nil, ('unsupported scheme "%s" (use http, https, socks5 or socks5h)'):format(scheme)
  end
  rest = rest:gsub('/+$', '')
  if rest:find('/') then
    return nil, 'must not contain a path (scheme://host:port only)'
  end
  local userinfo, hostport = rest:match('^([^@]*)@(.*)$')
  if not hostport then
    hostport = rest
  end
  local host, port_s
  if hostport:sub(1, 1) == '[' then
    host, port_s = hostport:match('^%[([%w%.%-:]+)%]:(%d+)$')
  else
    host, port_s = hostport:match('^([%w%.%-_]+):(%d+)$')
  end
  local port = tonumber(port_s)
  if not host or not port or port < 1 or port > 65535 then
    return nil, 'must look like "http://host:port" or "socks5://host:port"'
  end
  local loopback = host == 'localhost' or host == '::1' or host:match('^127%.') ~= nil
  return {
    scheme = scheme,
    host = host,
    port = port,
    loopback = loopback,
    userinfo = (userinfo ~= nil and userinfo ~= '') and userinfo or nil,
  }
end

---How the configured net proxy is applied: 'off' | 'direct' | 'tunnel'.
---@param cfg table|nil
---@return 'off'|'direct'|'tunnel'
function M.mode(cfg)
  if not cfg or type(cfg.net_proxy) ~= 'string' or cfg.net_proxy == '' then
    return 'off'
  end
  local info = M.parse_url(cfg.net_proxy)
  if not info then
    return 'off' -- validation rejects this at setup() time
  end
  local setting = cfg.net_proxy_forward
  if setting == true then
    return 'tunnel'
  elseif setting == false then
    return 'direct'
  end
  return info.loopback and 'tunnel' or 'direct'
end

---The URL to hand to the remote in DIRECT mode, or '' when the net proxy must
---not be used as-is there (tunnel mode / no proxy).
---
---|sshdev.bootstrap| puts this into the download script's $NET_PROXY; in
---tunnel mode the address would be the CLIENT's loopback, which is wrong
---on the remote -- the exported variables from |M.script_prefix| carry the
---tunnelled URL instead.
---@param cfg table|nil
---@return string
function M.direct_url(cfg)
  if M.mode(cfg) ~= 'direct' then
    return ''
  end
  return cfg.net_proxy
end

---URL of the net proxy AS SEEN FROM THE REMOTE for a tunnel on `rport`.
---socks5 is written as socks5h so name resolution happens at the client
---(the tunnel target is the net proxy, which can resolve names).
---@param scheme string
---@param rport integer
---@return string
function M.remote_url(scheme, rport)
  local s = scheme == 'socks5' and 'socks5h' or scheme
  return ('%s://127.0.0.1:%d'):format(s, rport)
end

---Net proxy variables for a tunnel on `rport` (both spellings).
---@param cfg table
---@param info table from |M.parse_url()|
---@param rport integer
---@return table<string,string>
function M.env_vars(cfg, info, rport)
  local url = M.remote_url(info.scheme, rport)
  local vars = {}
  if info.scheme == 'socks5' or info.scheme == 'socks5h' then
    -- a socks proxy is only meaningful as all_proxy for curl/git; the
    -- http_proxy pair would claim an HTTP CONNECT proxy to tools that do
    -- not parse a socks scheme there
    vars.all_proxy, vars.ALL_PROXY = url, url
  else
    for _, k in ipairs({ 'http_proxy', 'https_proxy', 'all_proxy' }) do
      vars[k] = url
    end
    for _, k in ipairs({ 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY' }) do
      vars[k] = url
    end
  end
  local no_proxy = cfg.net_proxy_no_proxy
  if type(no_proxy) == 'string' and no_proxy ~= '' then
    vars.no_proxy, vars.NO_PROXY = no_proxy, no_proxy
  end
  return vars
end

---Candidate remote loopback ports, in the order they are tried.
---@param cfg table
---@param parsed table from Util.parse_dest()
---@param layout table|nil
---@return integer[]
function M.candidates(cfg, parsed, layout)
  local base
  if type(cfg.net_proxy_remote_port) == 'number' then
    base = cfg.net_proxy_remote_port
  else
    base = Util.net_proxy_remote_port(parsed.dest, (layout and layout.workspace_profile_key) or '')
  end
  local list = {}
  for i = 0, 4 do
    local p = base + i
    if p >= 1 and p <= 65535 then
      list[#list + 1] = p
    end
  end
  return list
end

-----------------------------------------------------------------------
-- Active net proxy (per destination)
-----------------------------------------------------------------------

---Remember the tunnelled net proxy for `parsed`'s destination.
---@param state table { rport, client_port, url, vars }
---@param parsed table from Util.parse_dest()
function M.set_active(state, parsed)
  active = {
    dest = Util.format_dest(parsed),
    rport = state.rport,
    client_port = state.client_port,
    url = state.url,
    vars = vim.deepcopy(state.vars or {}),
    env = state.env ~= false,
  }
end

---The active tunnel for this destination, or nil.
---@param parsed table
---@return table? { dest, rport, client_port, url, vars }
function M.active_for(parsed)
  if not parsed or not active or active.dest ~= Util.format_dest(parsed) then
    return nil
  end
  return active
end

---Forget the tunnelled net proxy (new flow / teardown / stop).
function M.clear()
  active = nil
end

---`export KEY='value'` lines for the remote scripts, or ''. Empty in
---direct/off mode. Values are single-quoted, never sourced.
---@param parsed table
---@return string
function M.script_prefix(parsed)
  local state = M.active_for(parsed)
  if not state or not state.env then
    return ''
  end
  local keys = vim.tbl_keys(state.vars)
  table.sort(keys)
  local lines = {}
  for _, k in ipairs(keys) do
    lines[#lines + 1] = ('export %s=%s'):format(k, Util.shquote(state.vars[k]))
  end
  return table.concat(lines, '\n') .. '\n'
end

---Reverse forward specs for a long-lived tunnel's argv, or nil when the
---net proxy is not tunnelled for this destination.
---@param parsed table
---@return table[]? { { rport, host, port } }
function M.reverse_specs(parsed)
  local state = M.active_for(parsed)
  if not state then
    return nil
  end
  return { { rport = state.rport, host = '127.0.0.1', port = state.client_port } }
end

-----------------------------------------------------------------------
-- Flows (run inside a Proc.launch coroutine)
-----------------------------------------------------------------------

---Wait until ssh reports the reverse forward as installed (or died).
---
---ssh only gives a POSITIVE signal for `-R` at debug level
---(`-v`): "remote forward success for: listen 127.0.0.1:<port>". A busy
---remote port with ExitOnForwardFailure=yes instead prints "remote port
---forwarding failed" and exits. Neither marker plus a live process is
---treated as success (some builds are quieter), which is no worse than
---the plain "spawn and hope" behaviour.
---@param handle table from Ssh.start_net_proxy_forward()
---@param timeout_ms integer
---@return boolean ok
---@return string? err
local function wait_forward(handle, timeout_ms)
  vim.wait(timeout_ms, function()
    return handle.forward_ok == true or handle.forward_error ~= nil or not handle.alive
  end, 50)
  if handle.forward_ok then
    return true, nil
  end
  if handle.forward_error then
    return false, handle.forward_error
  end
  if not handle.alive then
    local tail = handle.stderr_tail()
    return false, tail ~= '' and tail or 'ssh exited while opening the forward'
  end
  Util.log('net proxy forward: ssh reported no verdict, treating the live tunnel as up')
  return true, nil
end

---Start the bootstrap reverse forward and make the net proxy the active
---environment for `parsed`. Must run inside a flow coroutine.
---
---Tries |M.candidates| in order; a busy remote port moves on to the next
---one, an authentication failure stops the loop (the address is fine, the
---credentials are not).
---@param cfg table
---@param parsed table
---@param layout table|nil
---@return table? handle Ssh tunnel handle (has .rport / .client_port)
---@return string? err
function M.start(cfg, parsed, layout)
  if M.mode(cfg) ~= 'tunnel' then
    return nil, 'net proxy not tunnelled (net_proxy_forward = "direct" or non-loopback host)'
  end
  local info, perr = M.parse_url(cfg.net_proxy)
  if not info then
    return nil, ('setup: "net_proxy": %s'):format(tostring(perr))
  end
  local Auth = require('sshdev.auth')
  local Ssh = require('sshdev.ssh')
  local errors = {}
  for _, rport in ipairs(M.candidates(cfg, parsed, layout)) do
    local handle = Ssh.start_net_proxy_forward(cfg, parsed, rport, info.port)
    if handle and handle.alive then
      local ok, ferr = wait_forward(handle, 8000)
      if ok then
        local state = {
          rport = rport,
          client_port = info.port,
          url = M.remote_url(info.scheme, rport),
          -- net_proxy_env = false: the tunnel alone (the workspace's env.txt is
          -- expected to set the variables itself)
          vars = cfg.net_proxy_env == false and {} or M.env_vars(cfg, info, rport),
          env = cfg.net_proxy_env ~= false,
        }
        M.set_active(state, parsed)
        handle.rport = rport
        handle.client_port = info.port
        Util.log(
          'net proxy %s:%d exposed on the remote as 127.0.0.1:%d',
          info.host,
          info.port,
          rport
        )
        return handle, nil
      end
      errors[#errors + 1] = ('127.0.0.1:%d: %s'):format(rport, tostring(ferr))
      handle.kill()
      if handle.stderr_tail and Auth.auth_failure_in(handle.stderr_tail()) then
        return nil, ('the reverse net proxy forward could not authenticate:\n%s'):format(
          handle.stderr_tail()
        )
      end
    else
      local tail = handle and handle.stderr_tail() or ''
      errors[#errors + 1] = ('127.0.0.1:%d: %s'):format(
        rport,
        tail ~= '' and tail or 'ssh could not be started'
      )
      if handle then
        handle.kill()
      end
      if tail ~= '' and Auth.auth_failure_in(tail) then
        return nil, ('the reverse net proxy forward could not authenticate:\n%s'):format(tail)
      end
    end
    Util.log('reverse net proxy forward rejected on 127.0.0.1:%d, trying the next port', rport)
  end
  return nil, ('could not expose the net proxy %s on the remote host:\n%s'):format(
    cfg.net_proxy,
    table.concat(errors, '\n')
  )
end

---Lua chunk run ON the remote server through the control channel: sets the
---net proxy variables (unsetting the ones that are gone) and verifies the
---reverse tunnel from the remote side. Self contained -- the uploaded
---config may not include sshdev.nvim.
M.PUSH_CHUNK = [[
local spec = select(1, ...)
local vars = (type(spec) == 'table' and type(spec.vars) == 'table') and spec.vars or {}
local keys = {
  'http_proxy', 'https_proxy', 'all_proxy', 'no_proxy',
  'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY',
}
for _, k in ipairs(keys) do
  if vars[k] == nil then
    pcall(function() vim.env[k] = nil end)
  end
end
for k, v in pairs(vars) do
  pcall(function() vim.env[k] = v end)
end
_G.SSHDEV_NET_PROXY_APPLIED = vim.deepcopy(vars)
-- verify the tunnel FROM THIS SIDE: a reverse forward whose ssh died leaves
-- every child process talking to a closed loopback port
local rport = type(spec) == 'table' and tonumber(spec.rport) or nil
if rport then
  local uv = vim.uv or vim.loop
  local tcp = uv and uv.new_tcp()
  if tcp then
    tcp:connect('127.0.0.1', rport, function(err)
      if err then
        vim.schedule(function()
          pcall(vim.notify, ('[sshdev] the net proxy tunnel is unreachable from this '
            .. 'server (127.0.0.1:%d): %s'):format(rport, tostring(err)), vim.log.levels.WARN)
        end)
      end
      pcall(function() tcp:close() end)
    end)
  end
end
]]

---Exposed for tests (the chunk is what the control channel sends).
M._push_chunk = M.PUSH_CHUNK

---Push the active net proxy into the RUNNING remote server (sets vim.env
---there). Best effort: without a control channel the variables come from
---the start script's exports on the next start.
---@param control table|nil { ch, remote_id } from the control channel
---@param parsed table
---@return boolean pushed
function M.push(control, parsed)
  if not control or type(control.ch) ~= 'number' then
    return false
  end
  local state = M.active_for(parsed)
  if not state or not state.env then
    return false
  end
  local ok = pcall(vim.fn.rpcnotify, control.ch, 'nvim_exec_lua', M.PUSH_CHUNK, {
    { vars = state.vars, rport = state.rport },
  })
  if not ok then
    Util.log('net proxy: control channel lost while pushing the variables')
    return false
  end
  Util.log('net proxy: %s pushed to the running server', state.url)
  return true
end

---Status line for :SshDevStatus, or nil when no net proxy is tunnelled.
---@param handle table|nil bootstrap reverse-forward handle (may be nil)
---@param cfg table|nil
---@return string?
function M.status_line(handle, cfg)
  if cfg and M.mode(cfg) == 'direct' then
    return ('net proxy: %s (used as-is on the remote)'):format(cfg.net_proxy)
  end
  local state = active
  if not state then
    return nil
  end
  local up = handle ~= nil and handle.alive == true
  return ('net proxy: %s -> %s remote 127.0.0.1:%d (%s)'):format(
    state.url,
    state.dest or '?',
    state.rport,
    up and 'bootstrap forward up' or 'carried by the session tunnel'
  )
end

return M
