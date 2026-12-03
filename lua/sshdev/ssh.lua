--- ssh/scp plumbing for sshdev.nvim.
---
--- * `run_script`   -- execute POSIX sh on the remote; the script travels on
---                     stdin so no client-side quoting is ever needed.
--- * `upload_*`    -- scp the staged config / shim with a RELATIVE source
---                     path and `cwd` (avoids the Windows "C:" drive-letter
---                     ambiguity in scp arguments).
--- * `start_tunnel` -- a detached `ssh -N -L` job that survives nvim exiting
---                     (the UI attach via :connect stops the local server).
--- * `start_forwards` -- the user port forwards of a workspace (forward.txt):
---                     ONE detached `ssh -N` carrying a `-L` per line.
---
--- All functions take the PARSED destination table from
--- `Util.parse_dest` (with .dest / .user / .host / .port), not a raw string.
---
--- When a password is in play (cfg.auth = "password", or the "auto" mode
--- after a fallback password was entered -- see sshdev.auth) every spawn
--- gets the askpass environment overlay via Auth.env(), so ssh/scp/tunnel
--- authentication never needs a terminal.

local M = {}

local Auth = require('sshdev.auth')
local Proc = require('sshdev.proc')
local Scripts = require('sshdev.remote_scripts')
local Util = require('sshdev.util')

---libuv handle (vim.uv in >= 0.10, vim.loop as legacy alias).
local uv = vim.uv or vim.loop

---Base ssh options applied to every invocation: bounded connect timeout,
---keepalives so dead networks are detected, and accept-new host keys
---(OpenSSH >= 7.6 required).
---@param cfg table
---@param parsed table
---@param bin string
---@param flagstyle 'ssh'|'scp'
---@return string[]
local function base_args(cfg, parsed, bin, flagstyle)
  local args = { bin }
  vim.list_extend(args, {
    '-o',
    'ConnectTimeout=15',
    '-o',
    'ServerAliveInterval=15',
    '-o',
    'ServerAliveCountMax=3',
    '-o',
    'StrictHostKeyChecking=accept-new',
  })
  if parsed.port then
    if flagstyle == 'scp' then
      vim.list_extend(args, { '-P', tostring(parsed.port) })
    else
      vim.list_extend(args, { '-p', tostring(parsed.port) })
    end
  end
  -- strictly non-interactive when no password is in play: without this an
  -- ssh that wants a password (no askpass, no console) HANGS until the
  -- command timeout instead of failing fast with a Permission-denied
  -- signature (the auto fallback relies on that fast failure).
  if Auth.needs_batch(cfg, parsed) then
    vim.list_extend(args, { '-o', 'BatchMode=yes' })
  end
  vim.list_extend(args, cfg.ssh_args or {})
  return args
end

---Environment for a local ssh/scp child: the workspace's injected variables
---merged with the askpass overlay (auth keys win). The lazy require keeps the
---env <-> ssh module cycle out of load time.
---@param cfg table
---@param parsed table
---@return table|nil
local function proc_env(cfg, parsed)
  local Env = require('sshdev.env')
  return Util.merge_env(Env.spawn_overlay(parsed), Auth.env(cfg, parsed))
end

---Text prepended to EVERY remote script (ahead of its own `set -eu`):
---the workspace's env.txt exports, the remote PATH augmentation, then the
---workspace's selected DevEnv snapshot.
---
---Order matters: an env.txt `PATH=...` is the BASE and the configured tool
---directories (cfg.remote_path_prepend) are prepended to it. Every remote
---action goes through |run_script|, so this one prologue covers the nvim
---download, the headless plugin install, the server start -- and therefore
---every child the server spawns later (LSPs, |:terminal|, nvim-treesitter's
---`tree-sitter build`) -- plus the small control scripts.
---@param cfg table
---@param parsed table
---@return string
function M.script_prologue(cfg, parsed)
  local Env = require('sshdev.env') -- lazy: env.lua requires this module
  local NetProxy = require('sshdev.net_proxy') -- lazy, same reason
  local DevEnv = require('sshdev.devenv') -- lazy: devenv requires this module
  -- order: the tunnelled net proxy first, then the workspace's env.txt
  -- (an explicit http_proxy=... there overrides the injected one), then the
  -- tool PATH augmentation, and finally the selected runtime so it has the
  -- highest PATH priority
  return NetProxy.script_prefix(parsed)
    .. Env.script_prefix(parsed)
    .. Scripts.path_augment(cfg.remote_path_prepend)
    .. DevEnv.script_prefix(parsed)
end

---Prologue WITHOUT DevEnv injection, for DevEnv's own probes.
---
---Keeps authentication, timeouts, net proxy and env.txt semantics, but an old
---venv/Node bin cannot make a manager look installed or a declaration look
---resolved.
---@param cfg table
---@param parsed table
---@return string
function M.clean_script_prologue(cfg, parsed)
  local Env = require('sshdev.env')
  local NetProxy = require('sshdev.net_proxy')
  return NetProxy.script_prefix(parsed)
    .. Env.script_prefix(parsed)
    .. Scripts.path_augment(cfg.remote_path_prepend)
end

---Lua chunk run ON the remote nvim server through the control channel.
---
---A server started BEFORE remote_path_prepend existed (or before a tool dir
---appeared) would keep the sshd PATH forever. This chunk prepends the
---configured directories to the RUNNING server's `vim.env.PATH`, so children
---started from now on (`:TSInstall`, |:terminal|, jobs) find the tools
---without a restart. Already-running children keep their environment -- the
---same trade-off as every runtime environment push.
---
---`dirs` are absolute (expanded client-side against the remote $HOME); only
---existing directories are added, deduplicated, and the order is preserved.
M.PATH_CHUNK = [[
local dirs = select(1, ...)
local path = vim.env.PATH or ''
local seen = ':' .. path .. ':'
local add = {}
for _, d in ipairs(dirs) do
  if d ~= '' and vim.fn.isdirectory(d) == 1 and not seen:find(':' .. d .. ':', 1, true) then
    add[#add + 1] = d
    seen = seen .. d .. ':'
  end
end
if #add > 0 then
  vim.env.PATH = table.concat(add, ':') .. ':' .. path
end
]]

---Push the configured PATH augmentation into a RUNNING server.
---
---Best effort: without a control channel (or with the feature disabled) the
---server keeps its environment; a stopped server gets it from the start
---script on the next :SshDevConnect.
---@param control table|nil { ch, remote_id } from open_control_channel()
---@param cfg table
---@param home string|nil remote $HOME, used to expand "~" entries
---@return boolean sent
function M.push_remote_path(control, cfg, home)
  local entries = (cfg and cfg.remote_path_prepend) or {}
  if not control or type(control.ch) ~= 'number' or #entries == 0 then
    return false
  end
  if type(home) ~= 'string' or home == '' then
    return false
  end
  local dirs = {}
  for _, entry in ipairs(entries) do
    dirs[#dirs + 1] = Util.expand_remote_home(entry, home)
  end
  local ok, sent = pcall(vim.fn.rpcnotify, control.ch, 'nvim_exec_lua', M.PATH_CHUNK, { dirs })
  if ok and sent == 1 then
    Util.log('remote PATH: augmentation pushed to the running server')
    return true
  end
  Util.log('remote PATH: the running server is unreachable; it applies on the next start')
  return false
end

---Run a POSIX sh script on the remote host. The script is fed on stdin of
---`sh -s`; parameters are embedded by the caller via Util.render().
---
---The script is prefixed with |script_prologue|: the workspace's injected
---environment (env.txt) is exported there and the configured tool
---directories are prepended to PATH, so the remote command sees both (the
---job's env only affects the LOCAL ssh process).
---opts.detach makes the ssh child survive this nvim exiting -- used by the
---server stop, whose whole point is to run while the UI client is already
---being torn down.
---Returns the await() result: { code, stdout, stderr, timed_out }.
---@param cfg table
---@param parsed table
---@param script string
---@param opts table|nil { timeout (s), label, detach }
---@return table
function M.run_script(cfg, parsed, script, opts)
  opts = opts or {}
  local prefix = M.script_prologue(cfg, parsed)
  if prefix ~= '' then
    script = prefix .. script
  end
  local args = base_args(cfg, parsed, cfg.ssh_bin, 'ssh')
  vim.list_extend(args, { '--', parsed.dest, 'sh', '-s' })
  local res = Proc.await({
    cmd = args,
    input = script,
    env = proc_env(cfg, parsed),
    timeout = opts.timeout and opts.timeout * 1000 or nil,
    label = opts.label,
    detach = opts.detach,
  })
  if Auth.is_auth_failure(res) then
    Auth.forget(parsed)
  end
  return res
end

---Run a remote script with the CLEAN prologue (no DevEnv injection).
---
---Used by DevEnv resolution, whose probes must see only the user's base
---environment (env.txt + configured tool dirs), never a previous selection.
---@param cfg table
---@param parsed table
---@param script string
---@param opts table|nil { timeout (s), label, detach }
---@return table
function M.run_script_clean(cfg, parsed, script, opts)
  opts = opts or {}
  local prefix = M.clean_script_prologue(cfg, parsed)
  if prefix ~= '' then
    script = prefix .. script
  end
  local args = base_args(cfg, parsed, cfg.ssh_bin, 'ssh')
  vim.list_extend(args, { '--', parsed.dest, 'sh', '-s' })
  local res = Proc.await({
    cmd = args,
    input = script,
    env = proc_env(cfg, parsed),
    timeout = opts.timeout and opts.timeout * 1000 or nil,
    label = opts.label,
    detach = opts.detach,
  })
  if Auth.is_auth_failure(res) then
    Auth.forget(parsed)
  end
  return res
end

---scp one local file (relative to `cwd`) to an absolute remote path.
---
---The remote path is passed RAW (no shell quoting): OpenSSH >= 9 scp uses
---the SFTP protocol by default, where the remote path never goes through a
---remote shell, and literal quotes in it make Windows' scp fail with
---"realpath ...: No such file / path canonicalization failed".
---
---opts.preserve adds `-p` (keep the local file mode/mtime on the remote --
---used for env.txt so a 0600 mirror stays 0600).
---Returns the await() result.
---@param cfg table
---@param parsed table
---@param cwd string
---@param filename string
---@param remote_path string
---@param timeout_s number|nil
---@param opts table|nil { preserve = boolean }
---@return table
function M.upload_file(cfg, parsed, cwd, filename, remote_path, timeout_s, opts)
  opts = opts or {}
  local args = base_args(cfg, parsed, cfg.scp_bin, 'scp')
  if opts.preserve then
    vim.list_extend(args, { '-p' })
  end
  vim.list_extend(args, { filename, parsed.dest .. ':' .. remote_path })
  local res = Proc.await({
    cmd = args,
    cwd = cwd,
    env = proc_env(cfg, parsed),
    timeout = timeout_s and timeout_s * 1000 or nil,
    label = 'scp',
  })
  if Auth.is_auth_failure(res) then
    Auth.forget(parsed)
  end
  return res
end

---Force a remote file's mode (e.g. env.txt 0600 after an upload).
---
---An upload cannot be trusted to deliver a restrictive mode: `scp -p` copies
---the local stat() mode, and on Windows that is 0666 even when libuv created
---the file with mode 0600 -- a secret-bearing file would silently become
---world-readable on the remote. The mode is therefore asserted with an
---explicit `chmod` over the same ssh path the other remote scripts use.
---@param cfg table
---@param parsed table
---@param remote_path string absolute remote file
---@param mode string digit mode, e.g. "600"
---@param timeout_s number|nil
---@return table res await() result; success reports `SSHDEV:CHMOD=ok`
function M.chmod_remote(cfg, parsed, remote_path, mode, timeout_s)
  local script = Util.render(Scripts.env_chmod, {
    PATH = Util.shsafe(remote_path, 'remote file'),
    MODE = Util.shsafe(tostring(mode), 'remote file mode'),
  })
  return M.run_script(cfg, parsed, script, {
    timeout = timeout_s,
    label = 'chmod',
  })
end

---scp one local directory (relative to `cwd`) INTO `remote_parent`
---(resulting in remote_parent/<dirname>/). The parent must exist.
---Returns the await() result.
---@param cfg table
---@param parsed table
---@param cwd string
---@param dirname string
---@param remote_parent string
---@param timeout_s number|nil
---@return table
function M.upload_dir(cfg, parsed, cwd, dirname, remote_parent, timeout_s)
  local args = base_args(cfg, parsed, cfg.scp_bin, 'scp')
  vim.list_extend(args, { '-C', '-r', dirname, parsed.dest .. ':' .. remote_parent })
  local res = Proc.await({
    cmd = args,
    cwd = cwd,
    env = proc_env(cfg, parsed),
    timeout = timeout_s and timeout_s * 1000 or nil,
    label = 'scp',
  })
  if Auth.is_auth_failure(res) then
    Auth.forget(parsed)
  end
  return res
end

---Spawn a detached `ssh` tunnel job and return its handle.
---
---ControlMaster is explicitly disabled for every tunnel: a multiplexed
---tunnel would die together with a short-lived ControlPersist master;
---these jobs must live as long as the remote session does. They run
---detached from nvim so the UI attach (:connect, which stops the local
---nvim server) does not kill them.
---
---`meta` carries the caller-specific handle fields (dest/lport/rport for
---the session tunnel, specs for the forward tunnel); the shared handle is
---{ job, alive, exit_code, kill(), stderr_tail(), ...meta }.
---
---meta.quiet suppresses the per-line log of ssh's stderr (the reverse
---net proxy forward runs with `-v`, whose debug chatter would flood the log).
---Either way the stderr is scanned for ssh's `-R` verdict -- the only
---POSITIVE confirmation a reverse forward gets: `remote forward success`
---/ `remote port forwarding failed` (see sshdev.net_proxy).
---@param cfg table
---@param parsed table
---@param args string[] full argv for the tunnel ssh
---@param meta table
---@return table handle
local function spawn_detached_tunnel(cfg, parsed, args, meta)
  -- password mode: the detached ssh process authenticates through askpass
  -- (verified on Windows: detached, console-less children still run it);
  -- the workspace's injected variables are merged underneath the auth keys
  local env = proc_env(cfg, parsed)
  local t = vim.tbl_extend('keep', meta, {
    alive = false,
    stderr = {},
  })
  function t.stderr_tail()
    return Util.tail(table.concat(t.stderr, '\n'), 8)
  end
  function t.kill()
    if t.job and t.job > 0 then
      pcall(vim.fn.jobstop, t.job)
    end
    t.job = nil
    t.alive = false
  end
  t.job = vim.fn.jobstart(args, {
    detach = true,
    env = env,
    on_stderr = function(_, data)
      for _, l in ipairs(data) do
        if l ~= '' then
          if l:find('remote forward success', 1, true) then
            t.forward_ok = true
          elseif l:find('remote port forwarding failed', 1, true) then
            t.forward_error = l
          end
          t.stderr[#t.stderr + 1] = l
          if #t.stderr > 20 then
            table.remove(t.stderr, 1)
          end
          if not t.quiet then
            Util.log('[tunnel] %s', l)
          end
        end
      end
    end,
    on_exit = function(_, code)
      t.alive = false
      t.exit_code = code
      Util.log('[tunnel] exited code=%s', tostring(code))
      if code ~= 0 and Auth.auth_failure_in(t.stderr_tail()) then
        Auth.forget(parsed)
      end
    end,
  })
  t.alive = type(t.job) == 'number' and t.job > 0
  if not t.alive then
    t.job = nil
  end
  return t
end

---argv for the session tunnel: `ssh -N -L 127.0.0.1:lport -> 127.0.0.1:rport`,
---plus optional extra forwards (the UI proxy adds a second `-L` for
---the client control channel) and optional REVERSE forwards (the tunnelled
---net proxy is a `-R` to the remote's loopback). Pure (spawns nothing),
---so the argument construction is unit-testable.
---@param cfg table
---@param parsed table
---@param lport integer
---@param rport integer
---@param extra table[]|nil additional forwards { lport, rport }
---@param reverse table[]|nil reverse forwards { rport, host, port }
---@return string[] args
function M.tunnel_args(cfg, parsed, lport, rport, extra, reverse)
  local args = base_args(cfg, parsed, cfg.ssh_bin, 'ssh')
  vim.list_extend(args, {
    '-N',
    '-L',
    ('127.0.0.1:%d:127.0.0.1:%d'):format(lport, rport),
  })
  for _, f in ipairs(extra or {}) do
    vim.list_extend(args, {
      '-L',
      ('127.0.0.1:%d:127.0.0.1:%d'):format(f[1], f[2]),
    })
  end
  for _, r in ipairs(reverse or {}) do
    vim.list_extend(args, {
      '-R',
      ('127.0.0.1:%d:%s:%d'):format(r.rport, r.host or '127.0.0.1', r.port),
    })
  end
  vim.list_extend(args, {
    '-o',
    'ControlMaster=no',
    '-o',
    'ExitOnForwardFailure=yes',
    '--',
    parsed.dest,
  })
  return args
end

---argv for the UI proxy's tunnel: the UI stream forward plus the
---control-channel forward, both on loopback, plus the reverse forwards the
---session needs (the tunnelled net proxy).
---
---The reverse forward lives HERE, and not in a separate ssh process,
---because scripts/ui_proxy.lua rebuilds this exact argv after a network
---drop: the UI proxy then comes back together with the UI tunnel instead of
---leaving the remote server pointing at a closed port.
---@param cfg table
---@param parsed table
---@param lport integer UI stream forward
---@param cport integer control-channel forward
---@param rport integer remote listen port
---@param reverse table[]|nil reverse forwards { rport, host, port }
---@return string[] args
function M.ui_proxy_tunnel_args(cfg, parsed, lport, cport, rport, reverse)
  return M.tunnel_args(cfg, parsed, lport, rport, { { cport, rport } }, reverse)
end

---Start the local forward `ssh -N -L 127.0.0.1:lport -> 127.0.0.1:rport`.
---
---Returns a handle table { job, alive, kill(), dest, lport, rport }.
---@param cfg table
---@param parsed table
---@param lport integer
---@param rport integer
---@param reverse table[]|nil reverse forwards { rport, host, port }
---@return table
function M.start_tunnel(cfg, parsed, lport, rport, reverse)
  local args = M.tunnel_args(cfg, parsed, lport, rport, nil, reverse)
  return spawn_detached_tunnel(cfg, parsed, args, {
    dest = parsed.dest,
    lport = lport,
    rport = rport,
  })
end

---argv for the BOOTSTRAP reverse forward of the net proxy:
---`ssh -N -R 127.0.0.1:rport -> 127.0.0.1:cport`.
---
---`-v` is deliberate: it is the only way ssh reports a reverse forward
---succeeding (`remote forward success for: listen ...`), which
---|sshdev.net_proxy| waits for before the remote download uses it.
---Pure, so the argv is unit-testable.
---@param cfg table
---@param parsed table
---@param rport integer remote loopback port to listen on
---@param cport integer client port of the net proxy
---@return string[] args
function M.net_proxy_forward_args(cfg, parsed, rport, cport)
  local args = base_args(cfg, parsed, cfg.ssh_bin, 'ssh')
  vim.list_extend(args, {
    '-v',
    '-N',
    '-R',
    ('127.0.0.1:%d:127.0.0.1:%d'):format(rport, cport),
    '-o',
    'ControlMaster=no',
    '-o',
    'ExitOnForwardFailure=yes',
    '--',
    parsed.dest,
  })
  return args
end

---Start the bootstrap reverse forward (see |net_proxy_forward_args|).
---Returns a handle with .rport / .client_port; the caller watches
---.forward_ok / .forward_error (see sshdev.net_proxy.start).
---@param cfg table
---@param parsed table
---@param rport integer
---@param cport integer
---@return table handle (`quiet`: `-v` chatter does not reach the log)
function M.start_net_proxy_forward(cfg, parsed, rport, cport)
  local args = M.net_proxy_forward_args(cfg, parsed, rport, cport)
  return spawn_detached_tunnel(cfg, parsed, args, {
    dest = parsed.dest,
    rport = rport,
    client_port = cport,
    quiet = true,
  })
end

---argv for the user port-forward tunnel: ONE `ssh -N` carrying every `-L`
---forward of the workspace's forward.txt. Pure (spawns nothing), so the
---argument construction is unit-testable.
---
---Each spec is { lport, rhost, rport } from sshdev.forward.parse(). The
---local side binds 127.0.0.1 (loopback only, like the session tunnel);
---ExitOnForwardFailure makes ssh exit when a port cannot be bound instead
---of silently dropping that one forward.
---@param cfg table
---@param parsed table
---@param specs table[] { lport = integer, rhost = string, rport = integer }
---@return string[] args
function M.forward_tunnel_args(cfg, parsed, specs)
  local args = base_args(cfg, parsed, cfg.ssh_bin, 'ssh')
  vim.list_extend(args, { '-N', '-o', 'ControlMaster=no', '-o', 'ExitOnForwardFailure=yes' })
  for _, s in ipairs(specs) do
    vim.list_extend(args, {
      '-L',
      ('127.0.0.1:%d:%s:%d'):format(s.lport, s.rhost, s.rport),
    })
  end
  vim.list_extend(args, { '--', parsed.dest })
  return args
end

---Start the user port-forward tunnel (see |forward_tunnel_args|). All
---forwards share ONE detached ssh process that is killed and replaced as a
---unit whenever forward.txt is saved again.
---
---Returns a handle table { job, alive, kill(), dest, specs }.
---@param cfg table
---@param parsed table
---@param specs table[] { lport = integer, rhost = string, rport = integer }
---@return table
function M.start_forwards(cfg, parsed, specs)
  local args = M.forward_tunnel_args(cfg, parsed, specs)
  return spawn_detached_tunnel(cfg, parsed, args, {
    dest = parsed.dest,
    specs = vim.deepcopy(specs),
  })
end

---Best-effort check whether a local TCP port is free (bind + close).
---Accurate on POSIX; on Windows libuv binds with SO_REUSEADDR, which
---succeeds even over another process's listener, so a "free" result is
---no guarantee there -- the authoritative verdict for the user forwards
---is the verified post-spawn wait (sshdev.forward), which catches
---whatever ssh could not bind.
---@param port integer
---@return boolean
function M.local_port_free(port)
  local tcp = uv.new_tcp()
  if not tcp then
    return false
  end
  local ok = tcp:bind('127.0.0.1', port)
  pcall(function()
    tcp:close()
  end)
  return ok == true or ok == 0
end

---Find a free local port at or above `base` (deterministic base).
---@param base integer
---@return integer? port
---@return string? err
function M.pick_local_port(base)
  local port = base
  for _ = 1, 16 do
    if M.local_port_free(port) then
      return port
    end
    port = port + 1
  end
  return nil, ('no free local port found near %d'):format(base)
end

return M
