--- Session orchestration for sshdev.nvim.
---
--- Two-level profile model:
---
---   nvim profile       reusable (config content + nvim version + client host):
---                      <root>/nvim-profiles/--<host>--<version>--<hash8>--/
---   workspace profile  per (client host, workspace): session + server state:
---                      <root>/workspace-profiles/--<host>--<ws-path>--/
---
--- Connect pipeline (async, driven by Proc.launch):
---
---   probe remote ─► resolve version + local config content hash ─► layout
---        │
---        ├─ ensure: nvim bin (shared by version) + profile/server state
---        │        (one ssh round trip, read-only for profiles)
---        │
---        ├─ server already running ─────────────────────────────► attach
---        │
---        └─ prepare profiles ─► upload session helper
---                 ├─ nvim profile .ready == config hash ─► start server
---                 └─ otherwise: scp config to staging ─► headless install
---                      ─► mark .ready ─► start server ─► tunnel ─► attach
---
--- The attach step has two shapes:
---
---   connect strategy + reconnect (default)  ─► local UI proxy
---        scripts/ui_proxy.lua owns the ssh tunnel and the UI channel; a
---        network drop rebuilds the tunnel and replays the UI attach instead
---        of exiting the local nvim (see lua/sshdev/ui_proxy.lua).
---   anything else                           ─► plain ssh -N -L tunnel
---        the UI attaches directly (:connect / terminal / command).
---
--- There is no quit hijacking: the remote server simply quits on :q and
--- saves session.vim on the way out, so the next connection restores it.

local Auth = require('sshdev.auth')
local Bootstrap = require('sshdev.bootstrap')
local Config = require('sshdev.config')
local DevEnv = require('sshdev.devenv')
local Env = require('sshdev.env')
local Forward = require('sshdev.forward')
local History = require('sshdev.history')
local Layout = require('sshdev.layout')
local Proc = require('sshdev.proc')
local UiProxy = require('sshdev.ui_proxy')
local NetProxy = require('sshdev.net_proxy')
local Ssh = require('sshdev.ssh')
local Util = require('sshdev.util')

local M = {}

local state = {
  -- { dest, port, workspace, workspace_profile, workspace_profile_key,
  --   nvim_profile, nvim_profile_key, remote_root, lport, rport, ui_proxy }
  info = nil,
  tunnel = nil, -- ssh tunnel handle (only when WE started it, non-proxy attach)
  ui_proxy = nil, -- local UI proxy handle (connect strategy with reconnect)
  net_proxy_fwd = nil, -- bootstrap `ssh -N -R` reverse forward of the NET proxy
  control = nil, -- RPC control channel to the remote server (remote pushes client-side actions)
  attached = false, -- a :connect was issued from this session
  keeper_gen = 0, -- generation counter of the control-channel keeper
  reconnected = false, -- at least one automatic reconnection happened
}

---Throw a user-facing error without Lua's "file:line:" prefix.
local function fail(msg)
  error(msg, 0)
end

---@return boolean ok
---@return string? err
local function guard_local()
  if vim.env.SSHDEV_REMOTE == '1' then
    return false, 'this nvim is the sshdev REMOTE server (the UI is attached to it): '
      .. 'run connection commands from the client -- :detach exits this UI (the '
      .. 'server keeps running), then run the command locally and :SshDevAttach. '
      .. 'Client-owned commands (:SshDevStop, :SshDevStatus, :SshDevSync, '
      .. ':SshDevInstall, :SshDevProfiles, :SshDevDevenv) are forwarded automatically'
  end
  -- Verified against real binaries: :detach exists since 0.11, but :connect
  -- (and --remote-ui) only since 0.12. Both ends are version-matched, so the
  -- local version is the requirement.
  if not Util.nvim_at_least(0, 12) then
    return false, ('sshdev.nvim needs Neovim >= 0.12 locally (found %s): '
      .. ':connect -- the command this plugin attaches with -- does not exist in 0.11'
    ):format(tostring(vim.version()))
  end
  return true, nil
end

---The attach step needs the :connect command (>= 0.12).
local function guard_connect()
  if vim.fn.exists(':connect') ~= 2 then
    return false, ('this Neovim has no :connect command (found %s); '
      .. 'sshdev.nvim needs 0.12 or newer'):format(tostring(vim.version()))
  end
  return true, nil
end

---Resolve a destination argument: a `remotes` key or a raw
---"[user@]host[:port]" spec.
---@param cfg table
---@param arg string|nil
---@return table? parsed
---@return string? err
local function resolve_dest(cfg, arg)
  if arg and cfg.remotes[arg] then
    local parsed, err = Util.parse_dest(cfg.remotes[arg])
    if not parsed then
      return nil, ('setup: remotes["%s"]: %s'):format(arg, err)
    end
    return parsed, nil
  end
  local spec = arg or cfg.host
  if not spec or spec == '' then
    return nil, 'no destination given'
  end
  local parsed, err = Util.parse_dest(spec)
  if not parsed then
    return nil, err
  end
  return parsed, nil
end

-----------------------------------------------------------------------
-- Attach
-----------------------------------------------------------------------

---Classify the UI we run in: the builtin TUI is the UI on channel 1,
---external GUIs attach over an RPC channel (> 1).
---@return 'headless'|'tui'|'external'
local function ui_kind()
  local uis = vim.api.nvim_list_uis()
  if #uis == 0 then
    return 'headless'
  end
  if #uis == 1 and uis[1].chan == 1 then
    return 'tui'
  end
  return 'external'
end

M.ui_kind = ui_kind

---Tell the user what actually happened after the UI client exits: both a
---detach and a real quit exit with code 0, so re-check the server.
local function report_after_ui_exit(cfg, code)
  local info = state.info
  if not info then
    if code ~= 0 then
      Util.notify(('the remote UI exited with code %d (:SshDevAttach to retry)'):format(code), vim.log.levels.WARN)
    end
    return
  end
  local parsed = Util.parse_dest(info.dest)
  if parsed then
    parsed.port = info.port
  end
  Proc.launch(function()
    local st = Bootstrap.server_status(cfg, parsed, {
      workspace_profile = info.workspace_profile,
      nvim_profile = info.nvim_profile,
    })
    if st and st.running then
      Util.notify('detached — the remote server keeps running (:SshDevAttach)')
      return
    end
    state.info = nil
    Util.notify(
      ('remote server for "%s" stopped%s'):format(
        info.workspace,
        st and st.has_session and ' (session saved; :SshDevConnect restores it)' or ''
      )
    )
  end)
end

---Run a `nvim --server <addr> --remote-ui` UI client in a terminal tab.
local function attach_via_terminal(cfg, addr)
  local prog = vim.v.progpath
  if not prog or prog == '' then
    fail('cannot determine the nvim binary path for the remote UI client')
  end

  vim.cmd('tabnew')
  local buf = vim.api.nvim_get_current_buf()

  local job = vim.fn.termopen({ prog, '--server', addr, '--remote-ui' }, {
    on_exit = function(_, code)
      vim.schedule(function()
        pcall(function()
          for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_buf(w) == buf then
              vim.api.nvim_win_close(w, true)
              break
            end
          end
        end)
        if vim.api.nvim_buf_is_valid(buf) then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        report_after_ui_exit(cfg, code)
      end)
    end,
  })
  if job <= 0 then
    fail('failed to start the remote UI client (nvim --server ... --remote-ui)')
  end
  vim.cmd('startinsert')
end

---Pick the attach strategy.
---
---Facts (verified against real binaries, not assumed):
---  * |:connect| is only parsed for a bare "host:port" address; a "tcp://"
---    scheme is NOT a valid nvim server address -- the UI detaches, fails to
---    attach and the process ends (this is what made it look like ":connect
---    does not work in a TUI" earlier).
---  * since Nvim 0.12, `nvim` starts a builtin UI client process plus an
---    embedded server, and the UI client implements the "connect" UI event,
---    so |:connect| re-attaches the terminal UI in place. (0.11 has no
---    |:connect| command at all; it only gained |:detach|.)
---  * external GUIs implement "connect" explicitly; headless has no UI.
---@param setting string  cfg.attach
---@param kind 'headless'|'tui'|'external'
---@return 'terminal'|'connect'|'command'
local function attach_strategy(setting, kind)
  if setting and setting ~= 'auto' then
    return setting
  end
  if kind == 'headless' then
    return 'command'
  end
  if vim.fn.exists(':connect') == 2 then
    return 'connect'
  end
  -- no :connect available: only the separate UI-client path can attach
  return 'terminal'
end

M.attach_strategy = attach_strategy

---Make local user-facing messages visible in the ATTACHED remote UI.
---
---After the UI ":connect"s to the remote server this nvim is headless, so
---its own `vim.notify()` output has no surface. Worse, a multi-line
---notification would make this headless nvim wait on an invisible
---"Press ENTER" prompt and freeze the RPC control channel. Installed right
---after a successful `:connect`; while it is active it REPLACES the local
---surface (see |Util.set_message_mirror|), so a forwarded |:SshDevStop|
---reports its progress into the remote UI without stalling the client.
---
---The closure reads `state.control` on every message, so it follows a
---channel that is re-opened after a reconnect, and a failed send is only
---logged (the command still runs).
local function install_message_mirror()
  Util.set_message_mirror(function(text, level, transient)
    local c = state.control
    if not c or type(c.ch) ~= 'number' then
      return true -- still suppress the local (headless) surface
    end
    local chunk = transient
        and 'local m = ...; vim.api.nvim_echo({{m, "None"}}, false, {})'
      or 'local m, l = ...; vim.notify(m, l or vim.log.levels.INFO)'
    local ok, sent = pcall(vim.fn.rpcnotify, c.ch, 'nvim_exec_lua', chunk, { text, level })
    if not ok or sent == 0 or sent == false then
      Util.log('message mirror: the attached UI could not be reached')
    end
    return true
  end)
end

---Attach this UI to the remote server according to cfg.attach.
---@param cfg table
---@param addr string "host:port" through the local tunnel
local function attach_ui(cfg, addr)
  local kind = ui_kind()
  local strategy = attach_strategy(cfg.attach or 'auto', kind)
  Util.log('attach strategy: %s (ui: %s)', strategy, kind)

  if strategy == 'connect' then
    local ok, aerr = guard_connect()
    if not ok then
      fail(aerr)
    end
    state.attached = true
    local cok, cerr = pcall(vim.cmd, ('connect %s'):format(addr))
    if not cok then
      state.attached = false
      fail(':connect failed: ' .. tostring(cerr))
    end
    -- The UI now lives in the remote server: local notifications have no
    -- surface and would block this headless nvim (hit-enter), so from here
    -- on they are mirrored into the attached UI.
    install_message_mirror()
    Util.log('UI attached via :connect %s', addr)
    return
  end

  if strategy == 'terminal' then
    attach_via_terminal(cfg, addr)
    Util.log('remote UI client started: nvim --server %s --remote-ui', addr)
    return
  end

  local cmd = ('nvim --server %s --remote-ui'):format(addr)
  Util.notify(('remote server is ready. Attach from a terminal with:\n\n  %s'):format(cmd))
  Util.log('attach command: %s', cmd)
end

---Open the RPC control channel to the remote server through the tunnel
---and announce our channel id (`_G.SSHDEV_CONTROL_CHANNEL` on the remote).
---The remote uses it to push CLIENT-side actions for commands typed
---inside the attached session (the forward.txt apply of |:SshDevForward|,
---the client-owned commands of |forward_to_client|):
---"remote -> rpcnotify -> nvim_exec_lua" runs in THIS nvim even while its
---UI is attached to the remote. Best-effort: nil when unavailable.
---@param lport integer local tunnel port
---@return table? control { ch, remote_id }
local function open_control_channel(lport)
  local addr = ('127.0.0.1:%d'):format(lport)
  local ok, ch = pcall(vim.fn.sockconnect, 'tcp', addr, { rpc = true })
  if not ok or type(ch) ~= 'number' or ch <= 0 then
    Util.log('control channel to %s unavailable (%s)', addr, tostring(ch))
    return nil
  end
  local iok, info = pcall(vim.fn.rpcrequest, ch, 'nvim_get_api_info')
  if not iok or type(info) ~= 'table' or type(info[1]) ~= 'number' then
    Util.log('control channel handshake on %s failed', addr)
    pcall(vim.fn.chanclose, ch)
    return nil
  end
  -- tell the remote which of ITS channel ids reaches us
  local aok = pcall(vim.fn.rpcnotify, ch, 'nvim_exec_lua',
    '_G.SSHDEV_CONTROL_CHANNEL = select(1, ...)', { info[1] })
  if not aok then
    pcall(vim.fn.chanclose, ch)
    return nil
  end
  Util.log('control channel up: the remote reaches us as channel %d', info[1])
  return { ch = ch, remote_id = info[1] }
end

---Close the control channel (detach/stop/teardown/re-open).
---The message mirror is intentionally NOT cleared here: an error raised
---after the teardown started must not fall back to the invisible local
---surface (a headless nvim would block on the hit-enter prompt). It is
---cleared by |teardown_local|, or replaced by the next install.
local function close_control_channel()
  if state.control then
    pcall(vim.fn.chanclose, state.control.ch)
    state.control = nil
  end
end

-----------------------------------------------------------------------
-- Client-owned commands (typed inside the ATTACHED remote session)
-----------------------------------------------------------------------

---Commands that can only run on the CLIENT: it owns the ssh tunnel, the
---UI proxy, the user forwards, both profile trees and the remote
---server process. Typed inside the attached remote UI they used to run in
---the remote server and fail (or, worse, report "no active session"):
---the remote now forwards the request over the control channel and the
---client executes it (|forward_to_client| / |_remote_command|).
---
---`target` commands take [dest] [workspace]; when the user passed
---neither, the receiver fills them from the ACTIVE session, so
---`:SshDevSync` inside the attached UI means "this workspace".
local CLIENT_COMMANDS = {
  SshDevStop = { method = 'stop' },
  SshDevStatus = { method = 'status' },
  SshDevSync = { method = 'sync', target = true },
  SshDevInstall = { method = 'install', target = true },
  SshDevProfiles = { method = 'profiles', target = true },
  SshDevDevenv = { method = 'devenv', target = true },
}

---True when `name` is a client-owned command (see CLIENT_COMMANDS).
---@param name string
---@return boolean
function M.is_client_command(name)
  return CLIENT_COMMANDS[name] ~= nil
end

---REMOTE side of the client-owned commands: hand the request to the nvim
---that owns this session. Returns true when the call was handled (so the
---public entry point does not run it in the remote server).
---
---Without a control channel the user gets actionable guidance instead of
---a confusing "no active session" result. Best effort: a dead channel is
---treated the same way.
---@param name string :SshDev* command name
---@param opts table|nil parsed command arguments
---@return boolean handled
function M.forward_to_client(name, opts)
  if vim.env.SSHDEV_REMOTE ~= '1' then
    return false
  end
  local ch = _G.SSHDEV_CONTROL_CHANNEL
  if type(ch) ~= 'number' then
    Util.notify(
      ('this is the sshdev remote server and the client control channel is not '
        .. 'available: run :%s from the client -- :detach exits this UI (the '
        .. 'server keeps running), then run the command in the local nvim and '
        .. ':SshDevAttach to return'):format(name),
      vim.log.levels.WARN
    )
    return true
  end
  local ok, sent = pcall(
    vim.fn.rpcnotify,
    ch,
    'nvim_exec_lua',
    'require("sshdev.session")._remote_command(select(1, ...))',
    { name, opts or {} }
  )
  if not ok or sent == 0 or sent == false then
    Util.notify(
      ('the client could not be reached; run :%s from the client (:detach, '
        .. 'then the command, then :SshDevAttach)'):format(name),
      vim.log.levels.WARN
    )
    return true
  end
  -- Transient ack: the result follows as ordinary notifications, and a
  -- history message would force an extra "Press ENTER" before it.
  Util.status((':%s was forwarded to the client (it owns the tunnel and the remote server)'):format(name))

  -- A failed stop leaves this server running, and by then the client has
  -- already closed the control channel: without this timer the failure
  -- would be silent here (the client logs it). A successful stop kills
  -- this nvim long before the timer fires.
  if name == 'SshDevStop' then
    vim.defer_fn(function()
      if vim.env.SSHDEV_REMOTE == '1' then
        Util.notify(
          'the client has not finished stopping this server: check the client '
            .. ':SshDevLog, then retry :SshDevStop',
          vim.log.levels.WARN
        )
      end
    end, 20000)
  end
  return true
end

---CLIENT side of |forward_to_client|: the attached remote session asked
---this nvim (the one that owns the tunnel) to run a client-owned command.
---
---Only whitelisted names are honored, so a remote cannot make the client
---execute arbitrary functions. `[dest] [workspace]` default to the ACTIVE
---session for the commands that accept them. Runs through the normal
---public entry points, so the outcome is mirrored into the remote UI (see
---|install_message_mirror|).
---@param name string
---@param opts table|nil
function M._remote_command(name, opts)
  if vim.env.SSHDEV_REMOTE == '1' then
    return -- never execute in the remote server itself
  end
  local spec = CLIENT_COMMANDS[name]
  if not spec then
    Util.log('ignoring a remote request for an unsupported client command: %s', tostring(name))
    return
  end
  opts = vim.deepcopy(type(opts) == 'table' and opts or {})
  local info = state.info
  if spec.target and info and opts.dest == nil and opts.workspace == nil then
    opts.dest = info.dest
    opts.workspace = info.workspace
    Util.log('remote :%s -> active session %s (%s)', name, info.dest, info.workspace)
  else
    Util.log('handling a remote request for :%s', name)
  end
  local ok, err = pcall(M[spec.method], opts)
  if not ok then
    Util.report_error(err)
  end
end

---Is the control channel still alive?
---
---A closed RPC channel keeps its id around for a moment and `rpcnotify` is
---the cheapest liveness probe (it returns 0 when the channel is unusable).
---@return boolean
local function control_channel_alive()
  local c = state.control
  if not c or type(c.ch) ~= 'number' then
    return false
  end
  local ok, res = pcall(vim.fn.rpcnotify, c.ch, 'nvim_exec_lua', 'return 1')
  return ok and res ~= 0 and res ~= false
end

---Open the bootstrap reverse forward of the net proxy (`net_proxy` +
---`net_proxy_forward`, see |sshdev.net_proxy|).
---
---The nvim download and the plugin install run over ssh BEFORE any
---long-lived tunnel exists, and they reach the net proxy only through this
---forward. The port is deterministic per workspace, so the forward
---reuses the same remote port across reconnects and already-started remote
---processes keep a working net proxy URL.
---
---Best effort: a failure is reported (the connection still proceeds --
---a `download_mirror` may be enough), never fatal.
---@param cfg table
---@param parsed table
---@param layout table
---@return boolean started true when THIS call opened the forward
local function start_net_proxy_forward(cfg, parsed, layout)
  if NetProxy.mode(cfg) ~= 'tunnel' then
    return false
  end
  if state.net_proxy_fwd and state.net_proxy_fwd.alive then
    return false
  end
  local handle, err = NetProxy.start(cfg, parsed, layout)
  if not handle then
    Util.notify(
      ('the net proxy could not be exposed on the remote host:\n%s\n'
        .. '(remote downloads/LSP installs will run without it)'):format(tostring(err)),
      vim.log.levels.WARN
    )
    return false
  end
  state.net_proxy_fwd = handle
  return true
end

---Stop the bootstrap reverse forward (no session is using it).
local function stop_net_proxy_forward()
  if state.net_proxy_fwd then
    state.net_proxy_fwd.kill()
    state.net_proxy_fwd = nil
  end
  NetProxy.clear()
end

---Hand the reverse net proxy forward over to the long-lived session tunnel.
---
---Two ssh processes cannot listen on the same remote port, so the
---bootstrap forward is stopped right before the session/UI proxy tunnel that
---carries the same `-R` starts. From then on a network drop rebuilds the
---forward together with the UI tunnel (scripts/ui_proxy.lua re-spawns the
---argv it was given).
---@param parsed table|nil destination whose active forward is wanted
---@return table[]|nil reverse specs for the tunnel argv
local function release_net_proxy_forward(parsed)
  local reverse = NetProxy.reverse_specs(parsed)
  if state.net_proxy_fwd then
    state.net_proxy_fwd.kill()
    state.net_proxy_fwd = nil
  end
  return reverse
end

---Push the workspace environment and replay the persisted forwards.
---Shared by both attach paths; `state.control` must be set.
---@param cfg table
---@param parsed table
---@param layout table
local function prepare_attached_session(cfg, parsed, layout)
  -- The tunnelled net proxy comes FIRST: the workspace's env.txt is the
  -- user's explicit configuration and must win over the injected net proxy
  -- variables (both write vim.env on the server).
  NetProxy.push(state.control, parsed)

  -- Inject the workspace environment into the server. A fresh start already
  -- inherited it from the start script's exports; this push also covers
  -- re-attaching to a running server and unsets variables removed from
  -- env.txt. Skip it when env_on_connect is off and nothing was saved.
  if cfg.env_on_connect ~= false or Env.active_for(parsed) then
    Env.push({ control = state.control })
  end

  -- Same idea for the remote PATH: a server started before
  -- remote_path_prepend existed (or before a tool dir appeared) keeps the
  -- sshd PATH, which hides cargo/pip/npm tools. Runs AFTER Env.push so an
  -- env.txt PATH stays the base. Best-effort: log only.
  Ssh.push_remote_path(state.control, cfg, layout and layout.home)

  -- Apply the COMPLETE DevEnv snapshot last: it is the highest-priority PATH
  -- layer and owns only its own variables/path entries. This also clears a
  -- previous selection when the current one is auto/off/no-match.
  local devenv_snapshot = DevEnv.active_for(parsed)
  if devenv_snapshot then
    DevEnv.push({ control = state.control, snapshot = devenv_snapshot })
  end

  -- re-apply the workspace's persisted forwards (forward_on_connect):
  -- async so it never delays the attach; its messages surface in the
  -- attached UI through the control channel.
  if cfg.forward_on_connect ~= false then
    local finfo = state.info
    Proc.launch(function()
      require('sshdev.forward').apply_connect({
        cfg = cfg,
        parsed = parsed,
        remote_root = finfo.remote_root,
        workspace = finfo.workspace,
        workspace_profile = finfo.workspace_profile,
        workspace_profile_key = finfo.workspace_profile_key,
        control = state.control,
      })
    end)
  end
end

---Record the connection in the history file.
---@param cfg table
---@param parsed table
---@param layout table
local function record_history(cfg, parsed, layout)
  History.record(cfg, {
    dest = Util.format_dest(parsed),
    workspace = layout.workspace,
    workspace_profile_key = layout.workspace_profile_key,
    nvim_profile_key = layout.nvim_profile_key,
  })
end

---Keep the RPC control channel alive across network drops.
---
---While the UI is attached through the UI proxy, THIS nvim becomes
---headless but keeps running (the UI detaches from its local server with
---:connect, the server stays alive). The control channel shares the UI
---UI proxy's ssh tunnel, so it dies with the network and must be re-opened
---after the UI proxy rebuilt the tunnel; forwards and env are re-applied on the new
---channel. Best effort: every failure is logged and retried.
---@param cfg table
---@param parsed table
---@param control_port integer local control forward of the UI proxy tunnel
local function start_control_keeper(cfg, parsed, control_port)
  state.keeper_gen = state.keeper_gen + 1
  local gen = state.keeper_gen
  local info = state.info
  local function tick()
    if state.keeper_gen ~= gen or state.info ~= info or not state.info then
      return
    end
    if vim.env.SSHDEV_REMOTE == '1' then
      return
    end
    if not control_channel_alive() then
      close_control_channel()
      local ch = open_control_channel(control_port)
      if ch then
        state.control = ch
        state.reconnected = true
        -- the mirror closure reads state.control, but a session that keeps
        -- running after a detach must still not fall back to the headless
        -- local surface: re-install it (idempotent) for an attached UI.
        if state.attached then
          install_message_mirror()
        end
        Util.log('control channel restored for %s', info.dest)
        pcall(vim.fn.rpcnotify, ch, 'nvim_echo', {
          { ('[sshdev] reconnected to %s'):format(info.dest) },
        }, true, {})
        -- replay env, remote PATH and the persisted forwards on the fresh
        -- channel (prepare_attached_session reads state.control/state.info)
        prepare_attached_session(cfg, parsed, info)
      end
    end
    vim.defer_fn(tick, 1500)
  end
  vim.defer_fn(tick, 1500)
end

---Attach through the local UI proxy (`cfg.reconnect`, connect strategy).
---
---The UI proxy owns the ssh tunnel and keeps the UI's local RPC channel open
---across drops: it rebuilds the tunnel and replays the UI attach on the new
---upstream, so the local nvim process never exits and the remote session is
---untouched. This function starts the UI proxy, verifies the remote server
---through its control forward, replays the session state and issues :connect.
---@param cfg table
---@param parsed table
---@param layout table
---@param rport integer remote server listen port
local function run_attach_ui_proxy(cfg, parsed, layout, rport)
  if state.tunnel then
    state.tunnel.kill()
    state.tunnel = nil
  end
  if state.ui_proxy then
    UiProxy.stop(state.ui_proxy)
    state.ui_proxy = nil
  end
  close_control_channel()

  Util.status('opening the ui proxy ...')
  -- The reverse forward of the net proxy rides on THIS tunnel (so a
  -- network drop rebuilds it too): stop the bootstrap forward first -- two
  -- ssh processes cannot listen on the same remote port.
  local reverse = release_net_proxy_forward(parsed)
  local handle, perr = UiProxy.start(cfg, parsed, rport, {
    key = layout.workspace_profile_key,
    reverse = reverse,
  })
  if not handle then
    fail(perr)
  end
  state.ui_proxy = handle
  state.info = {
    dest = Util.format_dest(parsed),
    port = parsed.port,
    workspace = layout.workspace,
    workspace_profile = layout.workspace_profile,
    workspace_profile_key = layout.workspace_profile_key,
    nvim_profile = layout.nvim_profile,
    nvim_profile_key = layout.nvim_profile_key,
    remote_root = layout.root,
    home = layout.home,
    lport = handle.ports.listen,
    rport = rport,
    control_port = handle.ports.control,
    ui_proxy = handle,
  }

  -- The UI proxy's tunnel comes up before :connect; prove that the remote
  -- server actually answers through it (a bare TCP accept is not enough:
  -- ssh accepts the local port before the remote target is known).
  local uv = vim.uv or vim.loop
  local deadline = uv.now() + cfg.timeouts.attach * 1000
  local control = nil
  local attempt = 0
  while uv.now() < deadline do
    attempt = attempt + 1
    if not UiProxy.alive(handle) then
      local tail = UiProxy.log_tail(handle)
      UiProxy.stop(handle)
      state.ui_proxy = nil
      state.info = nil
      fail(('the ui proxy died before the remote server answered:\n%s'):format(tail))
    end
    control = open_control_channel(handle.ports.control)
    if control then
      break
    end
    Util.log('remote server not answering through the ui proxy yet (attempt %d)', attempt)
    Proc.sleep(300)
  end
  if not control then
    local tail = UiProxy.log_tail(handle)
    UiProxy.stop(handle)
    state.ui_proxy = nil
    state.info = nil
    fail(('the remote nvim server did not answer through the ui proxy '
      .. 'at 127.0.0.1:%d after %ds.\n%s/server.log on the remote and '
      .. ':SshDevLog may help.\n%s'):format(
      handle.ports.listen,
      cfg.timeouts.attach,
      layout.workspace_profile,
      tail
    ))
  end
  state.control = control
  Util.log(
    'tunnel up through the ui proxy: 127.0.0.1:%d -> %s:127.0.0.1:%d',
    handle.ports.listen,
    parsed.dest,
    rport
  )

  prepare_attached_session(cfg, parsed)

  Util.status('attaching to the remote server ...')
  local ok, aerr = pcall(attach_ui, cfg, ('127.0.0.1:%d'):format(handle.ports.listen))
  if not ok then
    UiProxy.stop(handle)
    state.ui_proxy = nil
    state.info = nil
    close_control_channel()
    fail(aerr)
  end
  start_control_keeper(cfg, parsed, handle.ports.control)
  record_history(cfg, parsed, layout)
end

---Open the tunnel (or reuse an existing one) and attach.
---Must run inside a flow coroutine.
local function run_attach(cfg, parsed, layout, rport)
  local strategy = attach_strategy(cfg.attach or 'auto', ui_kind())
  if strategy == 'connect' and cfg.reconnect and vim.fn.exists(':connect') == 2 then
    return run_attach_ui_proxy(cfg, parsed, layout, rport)
  end

  if state.tunnel then
    state.tunnel.kill()
    state.tunnel = nil
  end

  local lbase = Util.local_port(parsed.dest, layout.workspace_profile_key)
  local lport
  local reverse
  if Proc.await_tcp_probe('127.0.0.1', lbase, 400, 2000) then
    lport = lbase
    Util.log('reusing the existing tunnel at 127.0.0.1:%d', lbase)
    -- A tunnel this session did not start cannot be given a new `-R`: keep
    -- the bootstrap reverse forward as the UI proxy's carrier (it lives until
    -- :SshDevStop / VimLeavePre, like the reused tunnel itself).
  else
    lport = select(1, Ssh.pick_local_port(lbase))
    if not lport then
      fail(('no free local port near %d (something holds the range)'):format(lbase))
    end
    if lport ~= lbase then
      Util.log('port %d is busy; the new tunnel uses %d', lbase, lport)
    end
    reverse = release_net_proxy_forward(parsed)
    state.tunnel = Ssh.start_tunnel(cfg, parsed, lport, rport, reverse)
  end

  state.info = {
    dest = Util.format_dest(parsed),
    port = parsed.port,
    workspace = layout.workspace,
    workspace_profile = layout.workspace_profile,
    workspace_profile_key = layout.workspace_profile_key,
    nvim_profile = layout.nvim_profile,
    nvim_profile_key = layout.nvim_profile_key,
    remote_root = layout.root,
    home = layout.home,
    lport = lport,
    rport = rport,
  }

  -- The ssh client needs a moment to authenticate and install the forward.
  local uv = vim.uv or vim.loop
  local deadline = uv.now() + cfg.timeouts.attach * 1000
  local reached = false
  local attempt = 0
  while uv.now() < deadline do
    attempt = attempt + 1
    if state.tunnel and not state.tunnel.alive then
      fail(('the ssh tunnel died (exit %s):\n%s'):format(
        tostring(state.tunnel.exit_code or '?'),
        state.tunnel.stderr_tail()
      ))
    end
    if Proc.await_tcp_probe('127.0.0.1', lport, 300, 1500) then
      reached = true
      break
    end
    Util.log('tunnel not answering yet (attempt %d)', attempt)
    Proc.sleep(300)
  end
  if not reached then
    local tail = state.tunnel and state.tunnel.stderr_tail() or '(reused tunnel)'
    if state.tunnel then
      state.tunnel.kill()
      state.tunnel = nil
    end
    fail(('the remote nvim server did not answer through the tunnel at 127.0.0.1:%d '
      .. 'after %ds.\n%s/server.log on the remote and :SshDevLog may help.\n%s'):format(
      lport,
      cfg.timeouts.attach,
      layout.workspace_profile,
      tail
    ))
  end

  Util.log('tunnel up: 127.0.0.1:%d -> %s:127.0.0.1:%d', lport, parsed.dest, rport)

  -- RPC control channel to the remote server: commands typed INSIDE the
  -- attached remote session (e.g. :SshDevForward's forward.txt save) push
  -- client-side actions through it ("remote -> rpcnotify -> nvim_exec_lua"
  -- runs in THIS nvim, whose UI is attached to the remote). Best-effort:
  -- the remote falls back to :detach guidance when it is unavailable.
  close_control_channel()
  state.control = open_control_channel(lport)

  prepare_attached_session(cfg, parsed, layout)

  Util.status('attaching to the remote server ...')
  attach_ui(cfg, ('127.0.0.1:%d'):format(lport))
  record_history(cfg, parsed, layout)
end

-----------------------------------------------------------------------
-- Shared front half
-----------------------------------------------------------------------

---Guards + destination resolution + remote probe.
---@param opts table
---@return table? cfg
---@return table? parsed
---@return table? probe
local function prepare_probe(opts)
  local cfg = Config.get()
  if opts.cfg then
    cfg = vim.tbl_deep_extend('force', cfg, opts.cfg)
  end

  local ok, err = guard_local()
  if not ok then
    Util.report_error(err)
    return nil
  end

  local parsed, derr = resolve_dest(cfg, opts.dest)
  if not parsed then
    Util.report_error(derr)
    return nil
  end

  -- explicit password mode: ask BEFORE the first ssh round trip, so the
  -- prompt is the first thing the user sees ("auto" does not prompt here;
  -- its fallback lives in Bootstrap.probe, Ssh.* prompts lazily).
  if Auth.mode(cfg) == 'password' then
    local pw, aerr = Auth.ensure(cfg, parsed)
    if not pw then
      Util.report_error(aerr)
      return nil
    end
  end

  local probe, perr = Bootstrap.probe(cfg, parsed)
  if not probe then
    Util.report_error(perr)
    return nil
  end
  -- The effective remote PATH (after the remote_path_prepend augmentation):
  -- the first thing to check when a remote tool (tree-sitter, an LSP, ...)
  -- is reported as missing, see :SshDevLog.
  local remote_path = probe.path or ''
  Util.log('remote PATH: %s', remote_path ~= '' and remote_path or '?')
  return cfg, parsed, probe
end

---Build the full remote layout for a connect-ish flow.
---@param opts table
---@return table? cfg
---@return table? parsed
---@return table? layout
---@return table? probe
local function prepare(opts)
  local cfg, parsed, probe = prepare_probe(opts)
  if not cfg then
    return nil
  end

  -- a path embedded in the destination ("host:~/proj") is also accepted
  local workspace = opts.workspace or parsed.path or cfg.workspace
  if opts.workspace and parsed.path then
    Util.report_error('destination already contains a workspace path; drop the second argument')
    return nil
  end

  local version, dev, warn = Bootstrap.resolve_version(cfg)
  if warn then
    Util.status(warn)
    Util.log('%s', warn)
  end
  if dev then
    Util.log('installing the nightly build remotely (local nvim is a dev build)')
  end

  local layout, lerr = Layout.build({
    home = probe.home,
    remote_root = cfg.remote_root,
    hostname = Util.os_hostname(),
    nvim_version = version,
    config_hash = Util.config_content_hash(cfg),
    workspace = workspace,
    workspace_profile_name = cfg.workspace_profile,
    nvim_profile_key = opts.nvim_profile or cfg.nvim_profile,
  })
  if not layout then
    Util.report_error(lerr)
    return nil
  end
  -- carried by every later ssh script in this flow so the DevEnv prologue can
  -- identify the workspace it belongs to (one workspace cannot leak into another)
  parsed.workspace_profile = layout.workspace_profile
  parsed.workspace = layout.workspace

  Util.log('nvim profile "%s" -> %s', layout.nvim_profile_key, layout.nvim_profile)
  Util.log(
    'workspace profile "%s" -> %s (workspace %s)',
    layout.workspace_profile_key,
    layout.workspace_profile,
    layout.workspace
  )
  return cfg, parsed, layout, probe
end

---Should this connection (re)install the config + plugins?
---
---The nvim profile key already is the config content hash, so `.ready`
---matching the hash means "this exact config + version is installed" and the
---expensive step can be skipped -- that is what makes a NEW workspace reuse
---the plugins of an existing profile.
---@param info table|nil Bootstrap.ensure() result
---@param layout table
---@param opts table|nil { force = boolean }
---@return boolean
function M.needs_bootstrap(info, layout, opts)
  opts = opts or {}
  if opts.force then
    return true
  end
  if not info then
    return true
  end
  return (info.np_ready or '') ~= layout.config_hash
end

---A user-supplied nvim profile key may not exist on the remote. Fall back to
---the content-derived profile with a warning instead of silently installing
---into a directory whose name does not describe its content.
---@param layout table
---@return table? auto_layout
local function fallback_layout(layout)
  return Layout.build({
    home = layout.home,
    remote_root = layout.root,
    hostname = layout.hostname,
    nvim_version = layout.nvim_version,
    config_hash = layout.config_hash,
    workspace = layout.workspace,
    workspace_profile_name = layout.workspace_profile_name,
    nvim_profile_key = 'auto',
  })
end

---Pure decision behind |apply_reuse()| (exported for tests):
---  'own'      bootstrap/refresh this client's own profile (auto key)
---  'reuse'    use an explicitly requested existing profile as-is
---  'fallback' the explicit profile is missing/incomplete -> use the auto key
---@param layout table
---@param info table Bootstrap.ensure() result
---@return 'own'|'reuse'|'fallback'
function M.reuse_action(layout, info)
  if not layout.explicit_nvim_profile then
    return 'own'
  end
  if layout.nvim_profile_key == Layout.auto_nvim_profile_key(layout) then
    return 'own'
  end
  if info and info.np_exists and (info.np_ready or '') ~= '' then
    return 'reuse'
  end
  return 'fallback'
end

---Decide whether an explicitly requested nvim profile can really be reused.
---
---Auto-derived keys are owned by this client: they are bootstrapped from the
---current config content, so the normal readiness rule applies.
---
---An explicit --nvim-profile key is a REUSED, immutable profile: its config is
---whatever was installed when it was created. The current local config must
---NOT be uploaded into it (that would break the "key == content hash"
---invariant). If the requested profile is missing or never finished
---installing, fall back to the auto profile with a warning.
---@param parsed table
---@param layout table
---@param info table Bootstrap.ensure() result (AUTO_* fields are used on fallback)
---@return table layout effective layout
---@return table info effective info
---@return boolean reuse_only true = use the profile as-is, no install
local function apply_reuse(parsed, layout, info)
  local action = M.reuse_action(layout, info)
  if action == 'own' then
    return layout, info, false
  end
  if action == 'reuse' then
    Util.log('reusing nvim profile %s as-is (explicit --nvim-profile)', layout.nvim_profile_key)
    return layout, info, true
  end
  local auto = fallback_layout(layout)
  if not auto then
    return layout, info, false
  end
  Util.notify(
    ('nvim profile %s %s on %s; using the auto profile %s instead'):format(
      layout.nvim_profile_key,
      info.np_exists and 'is incomplete (it never finished installing)' or 'does not exist',
      parsed.dest,
      auto.nvim_profile_key
    ),
    vim.log.levels.WARN
  )
  Util.log('explicit nvim profile unusable; fell back to %s', auto.nvim_profile_key)
  info.np_exists = info.auto_exists
  info.np_ready = info.auto_ready
  return auto, info, false
end

---Read the workspace's persisted env.txt and make it the active map for
---the rest of the flow (before ensure/install/start, so the exported
---variables reach every remote step and the server's process environment).
---
---The net proxy's reverse forward is opened first: the nvim download and
---the plugin install are the first remote steps that need the network, and
---they only reach the net proxy through that forward.
---@param cfg table
---@param parsed table
---@param layout table
---@return boolean net_proxy_forward_started true when this flow opened the forward
local function prepare_remote_env(cfg, parsed, layout)
  local started = start_net_proxy_forward(cfg, parsed, layout)
  if cfg.env_on_connect ~= false then
    Env.load(cfg, parsed, layout)
  end
  local _, derr = DevEnv.prepare(cfg, parsed, layout)
  return started, derr
end

-----------------------------------------------------------------------
-- Public flows
-----------------------------------------------------------------------

---`:SshDevConnect[!] [dest] [workspace]` — full pipeline or fast re-attach.
---@param opts table { dest?, workspace?, force?, reuse_only?, nvim_profile?, cfg? }
function M.connect(opts)
  opts = opts or {}
  Proc.launch(function()
    Env.clear()
    DevEnv.clear()
    local cfg, parsed, layout, probe = prepare(opts)
    if not cfg then
      return
    end
    local _, derr = prepare_remote_env(cfg, parsed, layout)
    if derr then
      fail(derr)
    end

    Util.status(('preparing nvim %s on the remote ...'):format(layout.nvim_version))
    local info, ierr = Bootstrap.ensure(cfg, parsed, layout, probe)
    if not info then
      fail(ierr)
    end
    Util.log('remote nvim: %s (%s)', info.bin, info.version_line)

    -- Explicit reuse: an existing profile is used AS-IS (no config upload, no
    -- plugin install). Missing/incomplete explicit profiles fall back to the
    -- auto profile with a warning.
    local reuse_only_profile
    layout, info, reuse_only_profile = apply_reuse(parsed, layout, info)

    -- Fast path: a server is already running for this workspace profile.
    if info.server == 'running' then
      if opts.force then
        Util.status('restarting the remote server ...')
        local kok, kerr = Bootstrap.stop_server(cfg, parsed, layout)
        if not kok then
          Util.notify(kerr, vim.log.levels.WARN)
        end
      else
        if not opts.reuse_only then
          Util.status('server already running — attaching')
        end
        local rport = tonumber((info.addr or ''):match(':(%d+)$'))
        if not rport then
          fail('the remote server is running but its listen address is unknown; run :SshDevConnect! to restart it')
        end
        return run_attach(cfg, parsed, layout, rport)
      end
    elseif opts.reuse_only then
      fail('no remote server is running for this workspace; use :SshDevConnect')
    end

    local bootstrap_needed = (not reuse_only_profile) and M.needs_bootstrap(info, layout, opts)
    if reuse_only_profile and opts.force then
      Util.notify(
        'explicit nvim profile reuse: config sync/install skipped (only the server is restarted)',
        vim.log.levels.WARN
      )
    end

    -- Create/refresh both profiles and their relative links, then the helper.
    local prep, perr = Bootstrap.prepare(cfg, parsed, layout, {
      own = not reuse_only_profile,
      staging = bootstrap_needed,
    })
    if not prep then
      fail(perr)
    end
    local helper, herr = Bootstrap.upload_helper(cfg, parsed, layout)
    if not helper then
      fail(herr)
    end

    -- Cold path: install into the nvim profile only when the content is not
    -- already there. A new workspace with the same config skips this.
    if bootstrap_needed then
      Util.status('uploading config (scp) ...')
      local up, uerr = Bootstrap.upload_config(cfg, parsed, layout)
      if not up then
        fail(uerr)
      end
      Util.status('installing plugins in the nvim profile ...')
      local commit, cerr = Bootstrap.commit_profile(cfg, parsed, layout, { force = opts.force })
      if not commit then
        fail(cerr)
      end
      Util.log(
        'nvim profile %s %s',
        layout.nvim_profile_key,
        commit.installed and 'installed' or 'already ready'
      )
    elseif reuse_only_profile then
      -- apply_reuse() already logged the as-is reuse; nothing else to do
    else
      Util.log(
        'reusing nvim profile %s (config content unchanged, plugins already installed)',
        layout.nvim_profile_key
      )
    end

    -- Start the server.
    local rbase = Util.remote_port(parsed.dest, layout.workspace_profile_key)
    local server, serr
    for attempt = 0, 2 do
      local rport = rbase + attempt
      Util.status(('starting remote server on 127.0.0.1:%d ...'):format(rport))
      server, serr = Bootstrap.start_server(cfg, parsed, layout, rport, opts.restore_session)
      if server then
        break
      end
      Util.log('start attempt failed: %s', tostring(serr))
    end
    if not server then
      fail(serr)
    end

    local rport = tonumber((server.addr or ''):match(':(%d+)$')) or rbase
    run_attach(cfg, parsed, layout, rport)
  end)
end

---`:SshDevInstall [dest] [workspace]` — bootstrap only, no server/attach.
function M.install(opts)
  opts = opts or {}
  -- client-owned command: typed in the attached remote UI it belongs HERE
  if M.forward_to_client('SshDevInstall', opts) then
    return
  end
  Proc.launch(function()
    Env.clear()
    DevEnv.clear()
    local cfg, parsed, layout, probe = prepare(opts)
    if not cfg then
      return
    end
    local net_proxy_forward_started, derr = prepare_remote_env(cfg, parsed, layout)
    if derr then
      fail(derr)
    end
    Util.status(('preparing nvim %s on the remote ...'):format(layout.nvim_version))
    local info, ierr = Bootstrap.ensure(cfg, parsed, layout, probe)
    if not info then
      fail(ierr)
    end
    local reuse_only_profile
    layout, info, reuse_only_profile = apply_reuse(parsed, layout, info)
    local bootstrap_needed = (not reuse_only_profile) and M.needs_bootstrap(info, layout, opts)

    local prep, perr = Bootstrap.prepare(cfg, parsed, layout, {
      own = not reuse_only_profile,
      staging = bootstrap_needed,
    })
    if not prep then
      fail(perr)
    end
    local helper, herr = Bootstrap.upload_helper(cfg, parsed, layout)
    if not helper then
      fail(herr)
    end

    if bootstrap_needed then
      Util.status('uploading config (scp) ...')
      local up, uerr = Bootstrap.upload_config(cfg, parsed, layout)
      if not up then
        fail(uerr)
      end
      Util.status('installing plugins in the nvim profile ...')
      local commit, cerr = Bootstrap.commit_profile(cfg, parsed, layout, { force = opts.force })
      if not commit then
        fail(cerr)
      end
    else
      Util.log('nvim profile %s is already installed (reuse only)', layout.nvim_profile_key)
    end

    -- no session follows: a forward this flow opened is a detached ssh job
    -- and must not outlive the command (one belonging to a live session stays)
    if net_proxy_forward_started then
      stop_net_proxy_forward()
    end
    Util.notify(
      ('nvim profile "%s" is ready — :SshDevConnect to start a server'):format(layout.nvim_profile_key)
    )
  end)
end

---`:SshDevSync [dest] [workspace]` — re-upload config + helper (and reinstall).
function M.sync(opts)
  opts = opts or {}
  -- client-owned command: the config lives on the client
  if M.forward_to_client('SshDevSync', opts) then
    return
  end
  Proc.launch(function()
    Env.clear()
    DevEnv.clear()
    local cfg, parsed, layout, probe = prepare(opts)
    if not cfg then
      return
    end
    local net_proxy_forward_started, derr = prepare_remote_env(cfg, parsed, layout)
    if derr then
      fail(derr)
    end
    local info, ierr = Bootstrap.ensure(cfg, parsed, layout, probe)
    if not info then
      fail(ierr)
    end
    -- Sync always targets THIS config's own profile: an explicitly reused
    -- profile belongs to some other config content and must not be overwritten.
    if layout.explicit_nvim_profile and layout.nvim_profile_key ~= Layout.auto_nvim_profile_key(layout) then
      local auto_layout = fallback_layout(layout)
      if auto_layout then
        Util.notify(
          ('cannot sync the explicitly reused nvim profile %s; syncing the auto profile %s instead'):format(
            layout.nvim_profile_key,
            auto_layout.nvim_profile_key
          ),
          vim.log.levels.WARN
        )
        layout = auto_layout
        info.np_exists = info.auto_exists
        info.np_ready = info.auto_ready
      end
    end

    local prep, perr = Bootstrap.prepare(cfg, parsed, layout, { own = true, staging = true })
    if not prep then
      fail(perr)
    end
    local helper, herr = Bootstrap.upload_helper(cfg, parsed, layout)
    if not helper then
      fail(herr)
    end
    Util.status('uploading config (scp) ...')
    local up, uerr = Bootstrap.upload_config(cfg, parsed, layout)
    if not up then
      fail(uerr)
    end
    Util.status('installing plugins in the nvim profile ...')
    local commit, cerr = Bootstrap.commit_profile(cfg, parsed, layout, { force = true })
    if not commit then
      fail(cerr)
    end
    if net_proxy_forward_started then
      stop_net_proxy_forward()
    end
    Util.notify(
      ('synced nvim profile "%s" (%s) — use :SshDevConnect! to restart the server'):format(
        layout.nvim_profile_key,
        layout.nvim_profile
      )
    )
  end)
end

---`:SshDevForward [dest] [workspace]` — edit this workspace's port
---forwards: the `forward.txt` of the workspace profile, fetched into a
---local buffer; saving that buffer re-uploads it and (re)starts the
---`ssh -N -L` forwards it describes (see |sshdev-forwards|).
---
---Without arguments the ACTIVE session's workspace profile is used (no
---extra round trip); with [dest] [workspace] it is resolved like the
---other commands. `--nvim-profile` is accepted but irrelevant: the
---forward file lives in the workspace profile, which does not depend on
---the nvim profile.
---@param opts table { dest?, workspace?, nvim_profile?, cfg? }
function M.forward(opts)
  opts = opts or {}
  -- The UI is ATTACHED to the remote server: the typed command runs in
  -- the REMOTE nvim, and forward.txt lives on that host -- open it there;
  -- its saves are applied CLIENT-side through the control channel.
  if vim.env.SSHDEV_REMOTE == '1' then
    return Forward.open_remote(vim.env.SSHDEV_WORKSPACE_PROFILE)
  end
  Proc.launch(function()
    local ok, err = guard_local()
    if not ok then
      return Util.report_error(err)
    end

    -- fast path: the active session already knows the workspace profile
    local info = state.info
    if not opts.dest and not opts.workspace and info and info.remote_root then
      local cfg = Config.get()
      if opts.cfg then
        cfg = vim.tbl_deep_extend('force', cfg, opts.cfg)
      end
      local parsed = Util.parse_dest(info.dest)
      if not parsed then
        return Util.report_error(('the active session destination "%s" is invalid'):format(info.dest))
      end
      parsed.port = info.port
      parsed.workspace_profile = info.workspace_profile
      parsed.workspace = info.workspace
      Util.log('forward: active session profile "%s"', info.workspace_profile_key)
      return Forward.open({
        cfg = cfg,
        parsed = parsed,
        remote_root = info.remote_root,
        workspace = info.workspace,
        workspace_profile = info.workspace_profile,
        workspace_profile_key = info.workspace_profile_key,
      })
    end

    if not opts.dest and not Config.get().host then
      return Util.notify(
        'no active sshdev session and no destination given: connect first '
          .. '(:SshDevConnect) or pass [dest] [workspace] to :SshDevForward',
        vim.log.levels.ERROR
      )
    end

    -- resolve exactly like the other commands (probe + layout)
    local cfg, parsed, layout = prepare(opts)
    if not cfg then
      return
    end
    Util.log('forward: workspace profile "%s" for %s', layout.workspace_profile_key, layout.workspace)
    Forward.open({
      cfg = cfg,
      parsed = parsed,
      remote_root = layout.root,
      workspace = layout.workspace,
      workspace_profile = layout.workspace_profile,
      workspace_profile_key = layout.workspace_profile_key,
    })
  end)
end

---`:SshDevEnv [dest] [workspace]` — edit this workspace's environment
---variables: the `env.txt` of the workspace profile, fetched into a local
---buffer; saving that buffer re-uploads it and injects the variables into
---the remote server and into every ssh-run script (see |sshdev-env|).
---
---Without arguments the ACTIVE session's workspace profile is used (no
---extra round trip); with [dest] [workspace] it is resolved like the
---other commands. `--nvim-profile` is accepted but irrelevant: env.txt
---lives in the workspace profile, which does not depend on the nvim profile.
---@param opts table { dest?, workspace?, nvim_profile?, cfg? }
function M.env(opts)
  opts = opts or {}
  -- The UI is ATTACHED to the remote server: the typed command runs in
  -- the REMOTE nvim, and env.txt lives on that host -- open it there; its
  -- saves are applied CLIENT-side through the control channel.
  if vim.env.SSHDEV_REMOTE == '1' then
    return Env.open_remote(vim.env.SSHDEV_WORKSPACE_PROFILE)
  end
  Proc.launch(function()
    local ok, err = guard_local()
    if not ok then
      return Util.report_error(err)
    end

    -- fast path: the active session already knows the workspace profile
    local info = state.info
    if not opts.dest and not opts.workspace and info and info.remote_root then
      local cfg = Config.get()
      if opts.cfg then
        cfg = vim.tbl_deep_extend('force', cfg, opts.cfg)
      end
      local parsed = Util.parse_dest(info.dest)
      if not parsed then
        return Util.report_error(('the active session destination "%s" is invalid'):format(info.dest))
      end
      parsed.port = info.port
      parsed.workspace_profile = info.workspace_profile
      parsed.workspace = info.workspace
      Util.log('env: active session profile "%s"', info.workspace_profile_key)
      return Env.open({
        cfg = cfg,
        parsed = parsed,
        remote_root = info.remote_root,
        workspace = info.workspace,
        workspace_profile = info.workspace_profile,
        workspace_profile_key = info.workspace_profile_key,
        control = state.control,
      })
    end

    if not opts.dest and not Config.get().host then
      return Util.notify(
        'no active sshdev session and no destination given: connect first '
          .. '(:SshDevConnect) or pass [dest] [workspace] to :SshDevEnv',
        vim.log.levels.ERROR
      )
    end

    -- resolve exactly like the other commands (probe + layout)
    local cfg, parsed, layout = prepare(opts)
    if not cfg then
      return
    end
    Util.log('env: workspace profile "%s" for %s', layout.workspace_profile_key, layout.workspace)
    Env.open({
      cfg = cfg,
      parsed = parsed,
      remote_root = layout.root,
      workspace = layout.workspace,
      workspace_profile = layout.workspace_profile,
      workspace_profile_key = layout.workspace_profile_key,
      -- no control channel here: the active session may belong to another
      -- workspace, and pushing its state would be wrong
    })
  end)
end

---Client-side receiver for a REMOTE-triggered env apply: env.txt was
---saved inside the ATTACHED remote nvim; the remote pushed the request
---through the control channel. Only the workspace of THIS session's
---tunnel is honored.
---@param profile string workspace profile dir the remote reported
function M._remote_env_apply(profile)
  if vim.env.SSHDEV_REMOTE == '1' then
    return -- never execute in the remote server itself
  end
  local info = state.info
  if not info or not state.control then
    return
  end
  if type(profile) ~= 'string' or profile ~= info.workspace_profile then
    Util.log('ignoring a remote env apply for %s', tostring(profile))
    return
  end
  local cfg = Config.get()
  local parsed = Util.parse_dest(info.dest)
  if not parsed then
    return
  end
  parsed.port = info.port
  parsed.workspace_profile = info.workspace_profile
  parsed.workspace = info.workspace
  Proc.launch(function()
    Env.apply_remote({
      cfg = cfg,
      parsed = parsed,
      remote_root = info.remote_root,
      workspace = info.workspace,
      workspace_profile = info.workspace_profile,
      workspace_profile_key = info.workspace_profile_key,
      control = state.control,
    })
  end)
end

---Build the DevEnv context for the ACTIVE session without another probe.
---@param cfg table
---@param info table
---@return table ctx
local function active_devenv_ctx(cfg, info)
  local parsed = Util.parse_dest(info.dest)
  parsed.port = info.port
  parsed.workspace_profile = info.workspace_profile
  parsed.workspace = info.workspace
  local layout = {
    workspace = info.workspace,
    workspace_profile = info.workspace_profile,
    workspace_profile_key = info.workspace_profile_key,
    root = info.remote_root,
    home = info.home,
  }
  return {
    cfg = cfg,
    parsed = parsed,
    layout = layout,
    control = state.control,
  }
end

---Does an explicit `{ dest, workspace }` request name the active session?
---@param cfg table
---@param info table
---@param opts table
---@return boolean
local function targets_active_session(cfg, info, opts)
  if opts.dest then
    local spec = cfg.remotes[opts.dest] or opts.dest
    local parsed = Util.parse_dest(spec)
    if not parsed or Util.format_dest(parsed) ~= info.dest then
      return false
    end
  end
  if opts.workspace then
    local function norm(path)
      path = vim.trim(path)
      if path:sub(1, 2) == '~/' then
        path = Util.join_remote(info.home or '', path:sub(3))
      end
      return (path:gsub('/+$', ''))
    end
    if norm(opts.workspace) ~= norm(info.workspace or '') then
      return false
    end
  end
  return true
end

---Report DevEnv status into the client surface.
---@param snapshot table|nil
---@param opts table
local function report_devenv_status(snapshot, opts)
  local lines = DevEnv.status_lines(snapshot, opts)
  for _, line in ipairs(lines) do
    Util.log('%s', line)
  end
  Util.notify(table.concat(lines, '\n'))
end

---`:SshDevDevenv [python|node] [auto|off|status|<value>]` —
---per-workspace development environments. The client owns mutations: typed
---inside the ATTACHED remote UI the command is forwarded here through the
---control channel, so persistence, resolution and the runtime push have one
---owner.
---@param opts table { action?, language?, value?, args?, dest?, workspace? }
function M.devenv(opts)
  opts = opts or {}
  if M.forward_to_client('SshDevDevenv', opts) then
    return
  end
  Proc.launch(function()
    local ok, err = guard_local()
    if not ok then
      return Util.report_error(err)
    end

    local req = { action = opts.action, language = opts.language, value = opts.value }
    if not req.action then
      local parsed_req, perr = DevEnv.parse_command(opts.args)
      if not parsed_req then
        return Util.report_error(perr)
      end
      req = parsed_req
    end

    local cfg = Config.get()
    if opts.cfg then
      cfg = vim.tbl_deep_extend('force', cfg, opts.cfg)
    end

    local info = state.info
    local use_active = info and info.remote_root and targets_active_session(cfg, info, opts)

    if use_active then
      local ctx = active_devenv_ctx(cfg, info)
      if req.action == 'status' then
        local snapshot = DevEnv.active_for(ctx.parsed)
        if not snapshot then
          DevEnv.load(cfg, ctx.parsed, ctx.layout)
          snapshot = DevEnv.resolve(cfg, ctx.parsed, ctx.layout, { strict = false })
        end
        return report_devenv_status(snapshot, {
          control = ctx.control,
          workspace = info.workspace,
          store = DevEnv._state().store,
        })
      end
      local _, serr = DevEnv.select(ctx, req)
      if serr then
        Util.report_error(serr)
      end
      return
    end

    if not opts.dest and not opts.workspace and not cfg.host then
      return Util.notify(
        'no active sshdev session and no destination given: connect first '
          .. '(:SshDevConnect) or pass { dest, workspace } through '
          .. 'require("sshdev").devenv()',
        vim.log.levels.ERROR
      )
    end

    local pcfg, parsed, layout = prepare(opts)
    if not pcfg then
      return
    end
    if req.action == 'status' then
      DevEnv.load(pcfg, parsed, layout)
      local snapshot = DevEnv.resolve(pcfg, parsed, layout, { strict = false })
      return report_devenv_status(snapshot, {
        workspace = layout.workspace,
        store = DevEnv._state().store,
      })
    end
    local _, serr = DevEnv.select({
      cfg = pcfg,
      parsed = parsed,
      layout = layout,
      control = nil,
    }, req)
    if serr then
      Util.report_error(serr)
    end
  end)
end

---Client-side receiver for a REMOTE-triggered apply: forward.txt was saved
---inside the ATTACHED remote nvim (this nvim's UI is attached to it, so
---the user edits the file in the remote session); the remote pushed the
---request through the control channel. Only the workspace of THIS
---session's tunnel is honored -- anything else (stale announce from an
---old session, another workspace's profile) is ignored.
---@param profile string workspace profile dir the remote reported
function M._remote_forward_apply(profile)
  if vim.env.SSHDEV_REMOTE == '1' then
    return -- never execute in the remote server itself
  end
  local info = state.info
  if not info or not state.control then
    return
  end
  if type(profile) ~= 'string' or profile ~= info.workspace_profile then
    Util.log('ignoring a remote forward apply for %s', tostring(profile))
    return
  end
  local cfg = Config.get()
  local parsed = Util.parse_dest(info.dest)
  if not parsed then
    return
  end
  parsed.port = info.port
  parsed.workspace_profile = info.workspace_profile
  parsed.workspace = info.workspace
  Proc.launch(function()
    require('sshdev.forward').apply_remote({
      cfg = cfg,
      parsed = parsed,
      remote_root = info.remote_root,
      workspace = info.workspace,
      workspace_profile = info.workspace_profile,
      workspace_profile_key = info.workspace_profile_key,
      control = state.control,
    })
  end)
end

---`:SshDevStop` — stop the remote server (saves session.vim) + tunnel.
---@param opts table|nil parsed command arguments (unused locally)
function M.stop(opts)
  -- Typed inside the ATTACHED remote UI this command used to run in the
  -- remote server, where it found no local session and did nothing. The
  -- tunnel, the UI proxy and the server handle live HERE.
  if M.forward_to_client('SshDevStop', opts) then
    return
  end
  Proc.launch(function()
    local cfg = Config.get()
    state.keeper_gen = state.keeper_gen + 1
    if state.tunnel then
      state.tunnel.kill()
      state.tunnel = nil
    end
    if state.ui_proxy then
      UiProxy.stop(state.ui_proxy)
      state.ui_proxy = nil
    end
    close_control_channel()
    stop_net_proxy_forward()
    Forward.kill()
    Env.clear()
    DevEnv.clear()
    local info = state.info
    if not info then
      return Util.notify('no active sshdev session to stop (local state only)')
    end
    local parsed = Util.parse_dest(info.dest)
    if parsed then
      parsed.port = info.port
    end
    local ok, err = Bootstrap.stop_server(cfg, parsed, { workspace_profile = info.workspace_profile })
    if not ok then
      fail(err)
    end
    state.info = nil
    Util.notify(('remote server for "%s" stopped (session saved)'):format(info.workspace))
  end)
end

---Auto nvim profile key for the current local config (for :SshDevStatus/health).
---@param cfg table
---@return string? key
---@return string? err
function M.auto_nvim_profile_key(cfg)
  local Keys = require('sshdev.keys')
  local version, _, _ = Bootstrap.resolve_version(cfg)
  local hash = Util.config_content_hash(cfg)
  local hash8 = Keys.config_hash8(hash)
  if not hash8 then
    return nil, 'cannot hash the local config'
  end
  return Keys.nvim_profile_key(Util.os_hostname(), version, hash8)
end

---`:SshDevStatus` — session, tunnel, profiles, remote server, history.
---@param opts table|nil parsed command arguments (unused locally)
function M.status(opts)
  -- the state it reports (profiles, tunnel, server pid) lives on the client
  if M.forward_to_client('SshDevStatus', opts) then
    return
  end
  Proc.launch(function()
    local cfg = Config.get()
    local lines = {}
    local tag, dev = Util.nvim_version_tag()
    lines[#lines + 1] = ('local nvim: %s%s'):format(tag, dev and ' (dev build)' or '')
    lines[#lines + 1] = ('client host: %s'):format(Util.os_hostname())
    local auto_key = M.auto_nvim_profile_key(cfg)
    if auto_key then
      lines[#lines + 1] = ('auto nvim profile: %s'):format(auto_key)
    end

    if state.info then
      local info = state.info
      local up = (state.tunnel and state.tunnel.alive) or state.attached or UiProxy.alive(state.ui_proxy)
      lines[#lines + 1] = ('session: %s'):format(info.dest)
      lines[#lines + 1] = ('workspace: %s'):format(info.workspace)
      lines[#lines + 1] = ('workspace profile: %s'):format(info.workspace_profile)
      lines[#lines + 1] = ('nvim profile: %s'):format(info.nvim_profile)
      lines[#lines + 1] = ('tunnel: %s (127.0.0.1:%d -> 127.0.0.1:%d)'):format(
        up and 'up' or 'down',
        info.lport or -1,
        info.rport or -1
      )
      if info.ui_proxy then
        lines[#lines + 1] = UiProxy.status_line(info.ui_proxy) or 'ui proxy: stopped'
        lines[#lines + 1] = ('reconnect: %s'):format(
          state.reconnected and 'used (the UI re-attached at least once)' or 'armed'
        )
        if state.control then
          lines[#lines + 1] = 'control channel: up'
        else
          lines[#lines + 1] = 'control channel: down (re-opening when the link returns)'
        end
      end
      local parsed = Util.parse_dest(info.dest)
      if parsed then
        parsed.port = info.port
      end
      local st = Bootstrap.server_status(cfg, parsed, {
        workspace_profile = info.workspace_profile,
        nvim_profile = info.nvim_profile,
        root = info.remote_root,
      })
      if st and st.running then
        lines[#lines + 1] = ('remote server: running (pid %s, %s)'):format(st.pid or '?', st.addr or '?')
        if st.server_np and st.server_np ~= info.nvim_profile then
          lines[#lines + 1] = ('running server profile: %s'):format(st.server_np)
          lines[#lines + 1] = '  (differs from the profile above; :SshDevConnect! restarts the server)'
        end
        lines[#lines + 1] = ('saved session: %s'):format(st.has_session and 'yes' or 'no')
      else
        lines[#lines + 1] = 'remote server: not running'
      end
    else
      lines[#lines + 1] = 'no active local session (remote servers may still be running)'
    end

    local proxyline = NetProxy.status_line(state.net_proxy_fwd, cfg)
    if proxyline then
      lines[#lines + 1] = proxyline
    end

    local fwd = Forward.status_line()
    if fwd then
      lines[#lines + 1] = fwd
    end

    local envline = Env.status_line()
    if envline then
      lines[#lines + 1] = envline
    end

    local devenvline = DevEnv.status_line()
    if devenvline then
      lines[#lines + 1] = devenvline
    end

    local entries = History.list()
    if #entries > 0 then
      lines[#lines + 1] = ('remembered workspaces: %d (:SshDevHistory to pick one)'):format(#entries)
    end

    for _, l in ipairs(lines) do
      Util.log('%s', l)
    end
    Util.notify(table.concat(lines, '\n'))
  end)
end

---List the nvim profiles that exist on the remote for this client host.
---@param opts table|nil { dest = string }
function M.profiles(opts)
  opts = opts or {}
  -- client-owned command: profiles are listed per CLIENT host
  if M.forward_to_client('SshDevProfiles', opts) then
    return
  end
  Proc.launch(function()
    local cfg, parsed, probe = prepare_probe(opts)
    if not cfg then
      return
    end
    local root = Util.remote_root_abs(cfg, probe.home)
    local list, err = Bootstrap.list_nvim_profiles(cfg, parsed, root)
    if not list then
      fail(err)
    end
    History.cache_nvim_profiles(
      parsed.dest,
      vim.tbl_map(function(p)
        return p.key
      end, list)
    )

    local lines = {
      ('nvim profiles on %s (client host %s):'):format(Util.format_dest(parsed), Util.os_hostname()),
    }
    if #list == 0 then
      lines[#lines + 1] = '  (none yet — :SshDevConnect installs one)'
    end
    for _, p in ipairs(list) do
      local used = ''
      if (p.workspace_count or 0) > 0 then
        used = ('  (%d workspace(s))'):format(p.workspace_count)
      end
      lines[#lines + 1] = ('  %s  %s  %s%s'):format(
        p.key,
        tostring(p.version or '?'),
        p.ready_hash and 'ready' or 'incomplete',
        used
      )
    end
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'reuse one with: :SshDevConnect <dest> <workspace> --nvim-profile=<key>'
    for _, l in ipairs(lines) do
      Util.log('%s', l)
    end
    Util.notify(table.concat(lines, '\n'))
  end)
end

---Open the connection picker (`:SshDevConnect` with no arguments).
---@param opts table|nil
function M.pick(opts)
  opts = opts or {}
  if vim.env.SSHDEV_REMOTE == '1' then
    return Util.notify(
      'the connection picker belongs to the client: :detach to return to it, '
        .. 'then run :SshDevConnect',
      vim.log.levels.WARN
    )
  end
  local cfg = Config.get()
  if opts.cfg then
    cfg = vim.tbl_deep_extend('force', cfg, opts.cfg)
  end
  local Picker = require('sshdev.picker')
  Picker.select(cfg, function(entry)
    if not entry then
      return
    end
    M.connect({
      dest = entry.dest,
      workspace = entry.workspace,
      nvim_profile = entry.nvim_profile_key,
      force = opts.force,
      cfg = opts.cfg,
    })
  end)
end

---Open the workspace history picker (`:SshDevHistory`): scans the remote
---workspace profiles of this client host (user isolation) and reuses their
---nvim profile key.
---@param opts table|nil { dest = string }
function M.pick_history(opts)
  opts = opts or {}
  if vim.env.SSHDEV_REMOTE == '1' then
    return Util.notify(
      'the history picker belongs to the client: :detach to return to it, '
        .. 'then run :SshDevHistory',
      vim.log.levels.WARN
    )
  end
  local cfg = Config.get()
  if opts.cfg then
    cfg = vim.tbl_deep_extend('force', cfg, opts.cfg)
  end
  local Picker = require('sshdev.picker')
  Proc.launch(function()
    Picker.select_history(cfg, function(entry)
      if not entry then
        return
      end
      M.connect({
        dest = entry.dest,
        workspace = entry.workspace,
        nvim_profile = entry.nvim_profile_key,
        cfg = opts.cfg,
      })
    end, { dest = opts.dest })
  end)
end

---Kill the local tunnel handle (VimLeavePre), except right after a
---successful :connect, where the local server is detached and keeps running
---(headless). The user forwards, the UI proxy and the control channel
---share the session's lifecycle.
function M.teardown_local()
  Util.set_message_mirror(nil)
  if state.attached then
    return
  end
  state.keeper_gen = state.keeper_gen + 1
  if state.tunnel then
    state.tunnel.kill()
    state.tunnel = nil
  end
  if state.ui_proxy then
    UiProxy.stop(state.ui_proxy)
    state.ui_proxy = nil
  end
  close_control_channel()
  stop_net_proxy_forward()
  Forward.kill()
  Env.clear()
  DevEnv.clear()
end

---Introspection for tests.
function M.state()
  return {
    info = state.info and vim.deepcopy(state.info) or nil,
    control = state.control ~= nil,
    attached = state.attached,
    tunnel_alive = state.tunnel and state.tunnel.alive or false,
    ui_proxy_alive = state.ui_proxy ~= nil and UiProxy.alive(state.ui_proxy),
    reconnected = state.reconnected,
    net_proxy_forward_alive = state.net_proxy_fwd ~= nil and state.net_proxy_fwd.alive == true,
    forward = Forward.applied(),
  }
end

return M
