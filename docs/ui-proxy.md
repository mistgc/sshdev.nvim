# sshdev.nvim UI Proxy — Technical Documentation

This document explains why sshdev.nvim needs a local **UI proxy** to keep an
attached session alive across network drops, and how that proxy works:
its process topology, the msgpack-RPC relay, the reconnect state machine,
the companion control-channel keeper, and its failure modes.

The connection pipeline and the control channel are described in
[remote-connection.md](remote-connection.md); port forwarding is covered in
[port-forwarding.md](port-forwarding.md). The net proxy is a separate
subsystem. The UI proxy is not the net proxy: it carries the local UI's RPC
stream and never routes user HTTP/SOCKS traffic.

---

## 1. What the UI proxy is

The UI proxy is a per-session, local RPC relay owned by a detached headless
Neovim process (`scripts/ui_proxy.lua`, managed by
`lua/sshdev/ui_proxy.lua`). It sits between the local UI client and the
remote Neovim server:

```text
nvim UI client --:connect--> 127.0.0.1:<listen>  [UI proxy]  <-- ssh -L --> remote
```

The proxy exists because the UI client must never be the process that
directly owns a channel to a network link that can disappear. Instead, the
UI attaches to a stable local socket, and the proxy owns the replaceable SSH
tunnel upstream.

| Property | Behavior |
| --- | --- |
| Enabled by | `reconnect = true` (the default) with the `connect` attach strategy |
| UI-facing side | `listen` TCP socket on `127.0.0.1`, never closed during an outage |
| Upstream side | An SSH `-L` forward to the remote server's `--listen` port |
| Process shape | Detached `nvim --headless -u NONE -i NONE`, independent of the user's config |
| Owns | The UI RPC stream, the session tunnel, and the tunnel's control forward |
| Does not own | The remote Neovim server or its in-memory session |
| Not to be confused with | The net proxy used for outbound remote traffic |

The `terminal` attach strategy starts its own UI client in a terminal tab and
is not supervised by the UI proxy. `reconnect = false` restores the direct
`:connect` behavior. `attach = 'command'` does not attach a UI at all.

---

## 2. Why a UI proxy is needed

### 2.1 The attached channel is a server channel

`:connect` attaches the builtin TUI to the remote server by handing the UI
client's **server channel** to that server. Neovim's UI client treats EOF on
this channel as "the server exited" and calls `exit_on_closed_chan()`. That
exits the entire local Neovim process.

Consequently, with a direct `:connect` attach, all of these are the same
event to the UI client:

- the remote server exited normally;
- the remote server crashed;
- the SSH tunnel was torn down;
- Wi-Fi, VPN or a laptop suspend interrupted the TCP connection.

The first two mean the UI has nothing left to display. The last two are
temporary network failures, but the direct attach path cannot tell them
apart without help.

### 2.2 The remote session is not the only state that matters

The remote server is a detached `nvim --headless` process. When the SSH link
dies, the remote server and its in-memory session keep running. That is
necessary but not sufficient:

- the local UI process would still exit as soon as its server channel closes;
- the UI client cannot simply run `:connect` again after it has become
  headless, because its UI is no longer attached to a channel;
- restarting from scratch requires a new local Neovim process and a new
  connection, so the in-place continuation of the session is lost;
- a headless local process left behind without a live UI would become an
  orphan.

The session survives on the remote, but a useful interactive session also
needs a stable local UI channel that outlives the network link.

### 2.3 Keepalives are not enough

SSH keepalives shorten how long a dead link can remain undetected
(`ServerAliveInterval=15`, `ServerAliveCountMax=3`). They do not prevent EOF
from reaching the UI client, and they cannot make the UI client keep its
process alive. A relay is needed between the UI and the volatile link.

### 2.4 Why the relay is a separate process

The process that owns the tunnel must survive the local Neovim process
becoming headless at `:connect`. It also must replace the SSH child and
replay protocol messages without depending on the user's configuration.
The UI proxy therefore runs as a detached headless Neovim with
`-u NONE -i NONE`, configured only through `SSHDEV_UI_PROXY_CONFIG` and the
plugin's `lua/` path.

The result is a clear split of responsibilities:

- the UI client owns the visible terminal;
- the proxy owns the stable downstream socket and the replaceable upstream;
- the remote server owns the session state.

Only the upstream is disposable.

---

## 3. Topology and the four local ports

```text
local machine
────────────────────────────────────────────────────────────────────

nvim UI client
    │  :connect 127.0.0.1:<listen>
    │  (stable downstream, never closed during an outage)
    ▼
UI proxy (detached headless nvim)
    │
    ├── relay ──► 127.0.0.1:<tunnel>  ── ssh -L ──► 127.0.0.1:<rport>
    │                                                (remote UI RPC)
    │
    ├── control forward 127.0.0.1:<control> ──► 127.0.0.1:<rport>
    │                                                (client control RPC)
    │
    └── 127.0.0.1:<admin>  (one-shot graceful stop)

remote machine
────────────────────────────────────────────────────────────────────
remote nvim --headless --listen 127.0.0.1:<rport>
```

All four listeners are loopback-only. The remote server never opens an
inbound port; reachability comes exclusively from the SSH tunnel.

| Port | Bound by | Purpose |
| --- | --- | --- |
| `listen` | UI proxy | The address passed to `:connect`; the UI-facing side of the relay |
| `tunnel` | SSH | Local side of the UI `-L`; the proxy connects upstream here |
| `control` | SSH | A second `-L`; used by the local Neovim process for the RPC control channel |
| `admin` | UI proxy | A connection on this port requests a graceful stop |

The port block starts at the deterministic
`Util.local_port(dest, workspace_profile_key)` value in `[20000, 39999]`.
The proxy uses four adjacent ports and probes them for collisions. If a
block is busy, the manager tries another block, up to six start attempts.
A tunnel bind failure on the first connection makes the proxy exit so the
manager can retry with a different block rather than leaving a half-started
session behind.

The proxy process is launched by `UiProxy.start`:

```text
nvim --headless -u NONE -i NONE -c "luafile <plugin>/scripts/ui_proxy.lua"
```

It is started with `detach = true`. Its configuration is passed as JSON in
`SSHDEV_UI_PROXY_CONFIG` and includes the four ports, the remote listen
port, the local server's `parent_pid`, the complete SSH argv, log and
readiness paths, and the reconnect title. The proxy inherits the workspace's
local environment overlay and the askpass overlay, so the SSH child can
authenticate without a terminal. The proxy itself is detached so it survives
`:connect`; the SSH child is intentionally not detached, so it cannot
outlive the proxy that owns the session.

---

## 4. Startup and the initial attach

The UI proxy path is selected only when the strategy is `connect` and
`reconnect` is enabled. The sequence is:

1. **Clean up the old local state.** `run_attach_ui_proxy` stops the previous
   proxy and plain tunnel, closes the old control channel, and releases the
   bootstrap net-proxy `ssh -R` forward. The reverse forward must be released
   because the UI proxy's tunnel will own it after the handover.
2. **Choose ports and start the proxy.** `UiProxy.start` picks a free
   four-port block and launches the detached headless process. The manager
   waits up to 10 seconds for the proxy's readiness marker, then waits for
   `listen` to accept connections and for the control forward to accept
   within `timeouts.attach` (default 30 seconds). If the process exits, the
   manager reports the tail of the proxy log.
3. **Bind and open the tunnel.** The proxy binds `listen`, writes the ready
   marker, binds the admin listener, and starts the SSH child with
   `Ssh.ui_proxy_tunnel_args`: `-N`, one `-L` for the UI stream, one `-L`
   for the control channel, optional `-R` forwards for the tunnelled net
   proxy, loopback-only endpoints, `ExitOnForwardFailure=yes`, and the normal
   SSH keepalives.
4. **Prove the remote server is reachable.** A TCP accept on the control
   forward only proves that ssh is listening locally. The client opens a real
   RPC connection to the control port, performs `nvim_get_api_info`, and
   records its remote channel id with
   `_G.SSHDEV_CONTROL_CHANNEL`. Only after this handshake does the client
   consider the remote server ready.
5. **Replay session state.** Before attaching, `prepare_attached_session`
   pushes the net-proxy variables, the workspace environment and the remote
   `PATH`, then asynchronously re-applies `forward.txt`.
6. **Attach the UI.** The client runs `:connect 127.0.0.1:<listen>`. The UI
   now has a stable local channel. The client installs the message mirror and
   starts `session.lua:start_control_keeper` so the separate control channel
   can be restored after a later reconnect.

The proxy itself waits for the UI's `nvim_ui_attach` message. It does not
synthesize an attach before it has seen the real one.

---

## 5. The msgpack-RPC relay

The downstream and upstream sides exchange Neovim's msgpack-RPC stream. The
proxy does not re-encode forwarded messages: it writes the original frame
bytes. `ui_proxy_proto.lua` supplies pure framing helpers that find complete
msgpack values, and the proxy decodes downstream message metadata only to
classify the RPC method and arguments that need special handling.

### 5.1 Messages captured or changed

| Message | Behavior |
| --- | --- |
| `nvim_ui_attach` | Captured from the UI stream. Its arguments are saved and replayed on every new upstream connection. |
| `nvim_set_client_info` | Captured and replayed after the attach on a new upstream. |
| `nvim_ui_try_resize` | Updates the saved attach geometry before being forwarded. |
| `nvim_input` / `nvim_paste` | Dropped while the upstream is down or the proxy is reconnecting. |
| Upstream RPC data (including redraw events) | Forwarded upstream-to-downstream unchanged. |
| Synthetic `set_title` | Sent downstream while reconnecting to show the visible status hint. |

The attach replay is the central trick. After a reconnect the UI client has
not sent another attach; its socket never closed. The proxy therefore sends
the captured `nvim_ui_attach` parameters on the fresh upstream. The remote
server sees a new UI attach, sends a full screen, and the unchanged local UI
receives it as an ordinary redraw.

### 5.2 Input and resize semantics

Input messages are intentionally not replayed. If the network is down for
seconds or minutes, a user may type into a frozen screen. Replaying that
`nvim_input` after the reconnect could execute a command long after the user
typed it, including a destructive one. Dropping input is the safe default;
the title tells the user that the link is being rebuilt.

Resize is different: the current terminal geometry must survive the
reconnect, so `nvim_ui_try_resize` updates the saved attach arguments and is
forwarded once an upstream attach is active.

### 5.3 One UI, plus readiness probes

The proxy expects exactly one UI client. A second connection after the real
UI has attached is closed. Before an attach has been observed, a connection
that sends no bytes and immediately closes is treated as a readiness probe,
not as the UI going away. A downstream connection that sent data and then
closed means the real UI disappeared; the proxy tears the session down.

The proxy also periodically parses the pending downstream buffer as complete
msgpack frames. Incomplete data stays buffered; malformed bytes are dropped
and logged instead of being forwarded forever.

---

## 6. The reconnect state machine

```text
upstream EOF
    │
    │ wait 300 ms for the SSH child state to settle
    ▼
┌───────────────────────────────┐
│ Is the SSH child still alive? │
└───────────────┬───────────────┘
                │ yes                         │ no
                ▼                             ▼
   remote server closed its UI       network/link failure:
   channel (:q, :detach, crash)      keep downstream open
   → close downstream               → write "reconnecting..." title
   → stop tunnel                    → stop tunnel
   → local UI exits                 → rebuild tunnel/upstream
                                     → replay captured attach
```

The decision matters: a live SSH child means the tunnel is healthy and the
remote server ended the UI channel (`:q`, `:detach`, or a crash). Reconnecting
in that case would resurrect a session that is gone or that the user asked to
stop. A dead SSH child means the link failed, so the downstream UI channel is
kept open while the upstream is rebuilt.

| Event | Action |
| --- | --- |
| Startup | Bind `listen`, write the ready marker, start the tunnel, connect upstream |
| Upstream EOF, SSH still alive | The remote server closed the UI channel: close downstream, stop the tunnel, exit |
| Upstream EOF, SSH dead | Keep downstream open, enter reconnecting, stop the old tunnel, retry with backoff |
| New upstream connected | Send the captured attach and client info, then relay normally |
| Tunnel bind failure before any successful connection | Exit so the manager can try a different port block |
| SSH authentication failure | Exit; the relay cannot prompt for a password, so the next connect asks again |
| UI downstream EOF after sending data | Stop the tunnel and exit; reap the detached local server if the UI had attached |
| Extra downstream connection after the UI attached | Close the extra connection |
| Admin port connection | Graceful stop without reaping the parent (the plugin requested teardown) |
| No UI attached within 180 seconds | Exit so a crashed/abandoned start does not become an invisible orphan |

### 6.1 Retry behavior

The proxy runs a 100 ms tick. While the tunnel is alive it can retry an
upstream connection without restarting ssh. If ssh itself exited, the tunnel
is restarted and its retry delay grows exponentially from 1 second up to
30 seconds. Once a new upstream is connected and the attach has been sent,
the backoff resets to 1 second and the reconnect state clears.

While reconnecting, the downstream UI receives a synthetic
`set_title` redraw such as `sshdev: reconnecting to <dest>…`. That is the only
visible feedback until the remote server sends its full redraw.

### 6.2 Ending the session

The proxy has three distinct stop paths:

- the UI went away after attaching: stop everything and `SIGTERM`
  `parent_pid`, because the detached local server must not survive without a
  UI;
- the plugin requested a stop through the admin port: stop everything but do
  not reap the parent, because the plugin is tearing down its own session;
- a fatal startup or authentication failure: close the downstream (if any),
  so an attached UI exits through the normal `:connect` path; the manager
  reports the startup failure from the proxy log.

---

## 7. The companion control channel

The UI relay carries the visible UI stream, but the local Neovim process also
needs a control channel to the remote server for attached-session commands,
environment pushes and forward replay. It uses the proxy's second SSH
forward, `control`.

When the network drops, the old SSH child dies and takes both forwards with
it. The UI proxy rebuilds the tunnel and replays the UI attach, while
`start_control_keeper` polls the control channel independently:

- every 1.5 seconds it checks the channel with a lightweight
  `nvim_exec_lua` notification;
- if the channel is dead, it closes the handle and opens a new one through
  the rebuilt control port;
- it installs the message mirror again when the UI is attached;
- it echoes `[sshdev] reconnected to <dest>` into the attached UI;
- it calls `prepare_attached_session` again, re-pushing net-proxy variables,
  `env.txt`, the remote `PATH`, and re-applying `forward.txt`.

The two recovery paths are related but not identical: the UI proxy restores
the screen and the UI RPC link; the keeper restores the side channel used by
the plugin. Both must be up before an attached session behaves as it did
before the drop.

---

## 8. Failure modes, guarantees and limits

| Scenario | Result |
| --- | --- |
| Wi-Fi/VPN drop or laptop suspend | The screen freezes, the title changes, input is dropped, and the proxy rebuilds the tunnel when the network returns |
| TCP reset / immediate link failure | Detected immediately because the upstream socket reports EOF |
| Silent link failure | Detected within the SSH keepalive budget: up to `15 × 3 = 45` seconds with the built-in options |
| Remote server quit, `:detach`, `:SshDevStop` or crash | The local UI exits; reconnect does not resurrect a server that deliberately stopped |
| SSH authentication failure | The proxy exits; the next `:SshDevConnect` can prompt again |
| Local port collision | The manager retries a different four-port block |
| Attached UI client disappears | The proxy stops the tunnel and reaps the detached local server |
| Plugin-requested teardown | The admin port stops the proxy without reaping the parent |
| Proxy never receives a UI | It exits after 180 seconds to avoid a headless orphan |

**Guarantees.**

- The remote Neovim server and its session are not restarted by a network
  drop. Only the SSH link and the UI attachment are rebuilt.
- The local UI socket stays open for the lifetime of the proxy, so the UI
  client does not see the network EOF.
- A new upstream receives a fresh `nvim_ui_attach`, so the remote side
  produces a full redraw rather than relying on stale screen state.

**Limits.**

- Reconnect repairs the **link**, not a dead remote server. Host reboot,
  `:q`, `:SshDevStop` and remote crashes still end the session; the next
  `:SshDevConnect` starts or restores it normally.
- Detection of a silent failure is bounded by SSH keepalives. A connection
  reset is faster; a black-holed link can take up to 45 seconds.
- Input typed while the upstream is unavailable is discarded, not queued.
- The `terminal` attach strategy has a separate UI client and is not
  supervised by the proxy.
- `reconnect = false` restores the direct `:connect` behavior, where EOF on
  the tunnel exits the local UI process.
- Only the `connect` strategy supports the proxy; the local Neovim must
  provide `:connect` (Neovim 0.12 or newer).
- The UI proxy is not a general network proxy. It does not carry HTTP,
  SOCKS or user service traffic; that is the separate net-proxy subsystem.

---

## 9. Configuration and diagnostics

`reconnect` is enabled by default. The relevant configuration is:

```lua
require('sshdev').setup({
  reconnect = true,      -- keep the UI alive across network drops
  attach = 'auto',       -- 'connect' (or 'auto' for a builtin TUI) uses the proxy
})
```

`attach = 'terminal'` and `attach = 'command'` do not use the UI proxy.
`reconnect = false` disables it for the `connect` strategy.

Useful diagnostics:

- `:SshDevStatus` reports a line such as
  `ui proxy: running (UI 127.0.0.1:<listen>, tunnel <tunnel>, control <control>)`;
- `:SshDevLog` shows the plugin's own log;
- each proxy writes `ui-proxy-<token>.log` under
  `stdpath('cache')/sshdev/`;
- the transient `ui-proxy-<token>.ready` marker is removed after startup;
- `SSHDEV_UI_PROXY_DEBUG=1` adds upstream data-frame diagnostics to the proxy
  log;
- startup failures include the tail of the proxy log in the error message.

The admin port is a one-shot stop channel used by `UiProxy.stop`; it is not
an RPC API and does not carry UI traffic.

---

## 10. Source index

| Module | Responsibility |
| --- | --- |
| `lua/sshdev/ui_proxy.lua` | Local manager: port-block selection, detached process launch, readiness waits, status and graceful stop |
| `scripts/ui_proxy.lua` | The standalone proxy: listener, SSH tunnel ownership, msgpack relay, reconnect state machine and shutdown |
| `lua/sshdev/ui_proxy_proto.lua` | Pure msgpack framing, message classification, input detection and synthetic UI-event encoding |
| `lua/sshdev/session.lua` | Attach pipeline, `run_attach_ui_proxy`, control channel and the control keeper |
| `lua/sshdev/ssh.lua` | SSH argument construction, including the UI proxy's tunnel argv and keepalives |
| `lua/sshdev/config.lua` | `reconnect` and `attach` defaults and validation |
