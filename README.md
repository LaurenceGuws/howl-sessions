# Howl Sessions

A small, exceptionally efficient resident terminal server and client protocol,
composed from Howl's independently usable PTY and VT. The eventual product is
remote terminal work with good interaction latency, cheap mobile data and
reliable return after disconnection. Linux loopback is the first development
route. iOS is deferred because the operator currently cannot sideload freely.

## Current checkpoint

The local Linux terminal uses published Howl PTY `0.1.7-dev.1` and Howl VT
`0.1.12-dev.1` with immutable Zig package hashes. On Zig 0.17.0:

```sh
zig build check test
```

`server/src/Terminal.zig` owns the child PTY and canonical VT. It completes only after
child exit and output drain. It keeps reading during reply backpressure and
accounts for writes the master did not accept at hangup. SIGCHLD wakes the
loop; only the PTY observes and reaps the child. Local input is a single
4 KiB slot, ordered between older and newer VT replies. Resize prepares the
VT, updates the PTY, then commits the VT. A timeout leaves the terminal owned.

`server/src/Server.zig` takes an explicit IPv4 or Unix bind endpoint. Its single-peer
integration test uses an ephemeral `127.0.0.1` port. Each connection gets one copied ASCII row and its revision.
The first peer disconnects, local input advances the detached child, and a
new TCP connection sees the newer row and the same child PID. The test admits
no terminal input and does not select a full-view wire encoding. There is no installed
resident, external listener, release or deployment.

The endpoint config is startup-only Lua, using system Lua 5.5.1 or a compatible
5.5 patch release. It selects either an explicit IPv4 endpoint or a Unix socket.
A loopback example:

    return { listen = { host = "127.0.0.1", port = 0 } }

Literal non-loopback bind addresses are accepted as config data; the foreground command refuses them until peer
authentication is implemented. The Lua
VM exposes no standard libraries or host I/O to config, is budgeted, and
closes before bind. The published lua-mod dependency owns protected execution,
budgets, and typed table iteration; server/src/Config.zig owns the Sessions schema.

The CLI follows the same pinned `cli-mod` grammar as the desktop tools.
`zig build install` stages both executables in `zig-out/bin/`.
The host exposes help, version, grammar discovery and shell completion.
Start the local server on its default private Unix socket:

    zig-out/bin/howl-session-server -- /usr/bin/bash

Pass **--config server.lua** only when selecting a different bind endpoint.

The command prints its actual endpoint and starts one terminal by default.
Use `--terminals 2` before `--` to start two independent PTYs with the same
command (up to 16). The foreground server exits with the last retired
child's status after draining its output. SIGINT/SIGTERM close the listener
and release all children. A separate command can read a snapshot:

    zig-out/bin/howl-session attach

The versioned handshake must finish before any snapshot is sent. Version 7
returns a new attachment ID, the terminal revision, geometry, cursor and the
visible UTF-8 text grid, capped at 4,096 cells. The receiver checks the frame
length, exact cell count and printable scalars before showing output.
Up to four pending connections can complete a hello, each with a three-second
deadline. A complete valid hello claims at most one attachment on its
selected terminal; it does not close other pending connections. A connect
alone never claims it. Each attachment holds at most one owned snapshot
with a send deadline. Styling and line
presentation are not encoded yet. Plain attach is read-only. Use an optional
literal input chunk to queue one request on the same attachment:

    howl-session attach --input "$input_bytes"

No newline is added. The request is limited to 4 KiB and must arrive in full
before any bytes are queued. A receipt means accepted by the terminal queue,
not executed by the child. No automatic replay occurs after disconnect.
The snapshot is captured before the input; a fresh attach reads the newer
view. Resize is a separate one-shot action and conflicts with input:

    howl-session attach --resize 30x100

The server bounds the new geometry before mutation, prepares the VT, updates
the PTY, then commits the VT. An accepted receipt means both now agree. A plain
attach never resizes the child. For continuous read-only views use:

    howl-session attach --watch

The watch blocks when the VT is unchanged. It acknowledges a frame only after
printing it, and the server sends only the latest changed view once that
credit returns. At most one frame is in flight per watcher; a missing
acknowledgment expires. A final changed view is drained on child exit.
Watch itself cannot submit input or resize. To drive one child interactively
over the same connection, use:

    howl-session attach --drive

Drive forwards standard input and prints live snapshots. Input receipts and
display credits are separate, so input can keep moving while the display is
blocked. On a foreground TTY, drive forwards keystrokes immediately with
local echo and line editing disabled. Press **Ctrl+]**, then **d** to detach;
press **Ctrl+]** twice to send a literal Ctrl+]. The client restores local
terminal settings on detach, disconnect, and handled termination signals
(not SIGKILL). Piped input stays byte-for-byte; its EOF stops forwarding,
not the child. Disconnect never replays input. A foreground drive sends its
initial size and the latest `SIGWINCH` size through the same acknowledged
control lane. A larger TTY keeps as many columns and then as many rows as
fit within the 512-per-axis and 4,096-cell bounds; zero-size observations
send nothing. Redirected stdin does not resize. With stdin and stdout on
the same foreground ANSI terminal, drive draws the grid and cursor in the
local alternate screen, leaving your original scrollback alone. The original
screen returns on detach, disconnect or handled termination. Redirected
output remains a plain snapshot stream. This view is text-only: styling and
scrollback are not carried over the wire. The Linux PTY smoke uses Python 3.

## Select a server

**attach** and **ls** use the same selector. No argument opens the private
local server at **$XDG_RUNTIME_DIR/howl-sessions/.server.sock**. A missing
socket is an error, not an empty inventory. A name looks up the entry in
the client Lua config: **$XDG_CONFIG_HOME/howl-sessions/config.lua**, or
**~/.config/howl-sessions/config.lua** when XDG_CONFIG_HOME is unset.
Use **--config FILE** to select a different client Lua file for a named
server.

    return {
      servers = {
        -- A socket on this machine, including one already forwarded by SSH.
        office = "unix:///run/user/1000/howl-forward/office.sock",
        -- SSH alias "brommer"; the destination is loopback on Brommer.
        lab = "ssh+tcp://brommer/127.0.0.1:4712",
        -- A direct loopback development listener on this machine.
        dev = "tcp://127.0.0.1:4712",
      },
    }

    howl-session ls
    howl-session ls office
    howl-session attach office --drive
    howl-session attach lab --drive

The CLI copies and validates the configured endpoints, then closes Lua.
An unknown name is an error. There is no scan or fallback. **ls** reads
one inventory, which may legitimately be empty. It never takes control
of a terminal.

Hopward owns the SSH stream for an ssh+tcp URI. OpenSSH uses the normal
user trust configuration, or the explicit absolute **--ssh-config** file.
No client listener is created. SSH -W carries TCP only; the unix URI
opens an existing owner-private socket, including an operator-provisioned
StreamLocal forward. A named URI does not change server listener admission.

This mode opens no TCP listener. The server creates a mode-0600 socket, checks
the peer UID, and refuses any occupied pathname. The client also checks the
peer UID, including when the peer is OpenSSH. For cross-machine use, forward
an owner-private local Unix socket to the remote one with OpenSSH
(local socket to remote socket); no application TCP port is needed. Attach to
the local socket with the same command. SSH carries the existing Sessions
wire bytes unchanged. Loopback TCP remains an unauthenticated development
option, not a substitute for the account boundary.

Historical source remains in Git; November's unpublished experiment has a
separate verified recovery record. See decisionlog.md for prior decisions.

Howl's local application is independent. Howl Sessions does not own VT parsing,
fonts, rendering, a local desktop or process primitives. It owns when terminals
are created, attached, detached, serviced, recovered and destroyed.

## Ownership model

An attachment client selects a server endpoint. The server owns sessions;
each session owns its terminal instances, and each terminal owns a PTY child
and canonical VT. Session names are scoped to a server. Terminals have
numeric IDs unique within the server run, not required names. A session
keeps terminal order, so tab positions can compact after a removal without
changing any surviving ID. Disconnect releases an attachment, not the
terminal.

Use the numeric ID in the first column of `ls`, not the tab number or
caption: `howl-session attach --terminal 1` or
`howl-session attach office --terminal 1 --drive`. The same selector works
with one-shot input or resize and with watch. A missing ID fails without
attaching or submitting input. IDs are scoped to the selected server run;
run `ls` again after switching servers or restarting one.

The foreground entrypoint bootstraps one session with one or more terminals.
Omitting `--terminal` selects the first live terminal in session order.
When a child exits, its terminal is removed after output and any final
watch view drain. The remaining tabs compact without changing IDs and can
be driven or watched independently. Session management does not require new Lua keys.

## Local lifecycle and inventory

Run the default server in the foreground, then use **ls**, **attach --drive**,
or **stop** from another shell. Closing the attachment leaves the server
and child running. **stop** asks that server to shut down even while another
client is watching. It does not run a PID-file kill.

**howl-session-server --name NAME** can still launch a separate foreground
development server under **$XDG_RUNTIME_DIR/howl-sessions/NAME.sock**.
Name those endpoints explicitly with unix URIs to inspect or attach to
them; neither command scans their directory. **stop NAME** still addresses
that exact local development socket. A duplicate name is refused before
starting a child, and no socket owned by another process is reclaimed.

Use `howl-session session ls` for the local session names, `session new NAME`
to create an empty session, `session rename NAME NEW_NAME` to change its
lookup name without affecting attachments, and `session rm NAME` to remove
an empty session. A nonempty session is refused. A session created explicitly
can remain empty; the bootstrap session still retires on its last terminal.
The server exits when it has no sessions left.

Within a session:

    howl-session session terminal ls NAME
    howl-session session terminal new NAME
    howl-session session terminal rename NAME ID LABEL
    howl-session session terminal rm NAME ID

`new` uses the server's startup command and prints the created terminal ID.
It shares the 16-terminal cap with startup. `rename` sets a shared tab label,
not a new identity; pass an empty string to restore the latest VT title or
tab number. `rm` closes only the selected terminal and its child, and never
targets a terminal in another session. These commands address the default
local server; on a lost acknowledgment, check `ls` before retrying.

Inventory lists the selected server's sessions, stable terminal IDs, and
effective tab captions in order. **--label** on server startup sets a
shared caption; otherwise inventory reads the current VT title, with
termN as the fallback. Inventory is a snapshot, not a subscription or
rename API. A startup label applies to the first terminal only.

## Source and build owners

- server/ builds **howl-session-server** and owns terminal lifecycle and
  configuration. **server/src/Protocol.zig** defines messages, bounds, and
  codecs shared with the client. **Socket.zig** owns Linux stream I/O.
- server/src/Client.zig is the shared **client** module's entry point. It shares
  the wire and socket files with the server but imports no server
  implementation. The server executable does not import **Client.zig**.
- cli/ consumes that client module and owns terminal input, display
  and the **howl-session** CLI. It uses Lua for explicit route config, but
  does not compile or link the server, PTY or VT, or resolve those dependencies.
- The top-level build stages both owner artifacts and runs their checks,
  repository audit, and private Unix, owned route, and two-terminal lifecycle smoke tests.

Run **zig build check test** at the checkout root or either build root.
The CLI build reads the server-owned client source from the same checkout. Run
**zig build install** at the top level to stage both executables in
**zig-out/bin/**, or at a build root to stage just its executable.

## First design to challenge

Start with a foreground Linux resident, a single writer for resident state,
nonblocking TCP and PTY readiness, and finite service turns. The first consumer
is a small Linux reference client, not a GUI framework. Learn from Fleet's exact
identity and lifecycle handling, Hopward's readiness and incarnation fences,
and Comrade's detached execution and bounded history. Do not import their
application policies or create a generic server substrate.

```text
Client  <--- bounded binary messages --->  Resident
                                            | owns terminal lifetimes
                                            +-- PTY <--> child
                                            +-- canonical VT
```

- Server services PTY output, replies and input in an explicit order. Only it
  mutates canonical VT. A terminal outlives attachment; a peer never owns a
  process by holding a socket. Attaching alone never resizes it.
- A single controller is admitted explicitly. Input and resize are serialized;
  stale generations cannot target a new terminal or attachment. Uncertain
  input is not automatically replayed after disconnect.
- The initial reactor candidate is one readiness-driven loop with finite work
  per owner. Watch writes only while pending, arm only needed deadlines, and
  fence descriptor reuse. Child exit and stream EOF are separate facts. Select
  the child-exit mechanism against the actual PTY API before implementing it.
- Observe synchronously from a coherent VT cut. Finish copying or encoding any
  borrowed data before mutation; network sends only owned bounded bytes.
  Prefer one reusable encoder scratch and small per-peer pending storage; no
  detached observer queue or per-peer full VT copy by default. A partially sent
  frame must finish or the connection must close; unsent replaceable updates
  may be coalesced if the next frame has a valid baseline. Bound both byte
  storage and per-turn encoding work so encoding cannot starve PTY service.
- On reconnect, current view and control come first, old history on demand.
  Persistent configuration and live process recovery remain distinct future
  work. No command replay or claim that child memory survives a resident restart.

## Network design is the principal research problem

TCP and binary messages remain the selected constraints. The payload format,
compression strategy, frame layout and acknowledgement policy are not decided.
The current Howl VT exposes semantic/content sequences, terminal occurrence,
row generations, borrowed active rows, scalar sequences, line geometry and
presentation facts. Compare them only within the documented lifetime/bank/
geometry/palette scope. They make revision-based semantic updates worth testing
without a second mutation journal in VT. They do not themselves define a wire
format or prove a complete remotely renderable state.

Compare two direct contenders first:

1. Raw PTY/event delivery with a well-defined bootstrap/recovery contract and
   server-owned replies. Never mistake repaint text for a full parser checkpoint.
2. Canonical semantic view with a full bootstrap and bounded revision-based
   updates. Start with simple row/span encodings and exact fidelity; test row
   moves, attribute runs and scalar coding only where measured benefit warrants.

Use a straightforward full-view representation as a correctness and cost
reference, not a permanent compatibility mode. Revisit compressed variants or
adaptive modes only after measuring the uncompressed forms. A client that falls
behind must be able to recover without retaining an unlimited delta chain. A
semantic receiver must not expose half-applied frames or accept a delta against
an unknown base. Frame lengths and counts are validated before allocation;
never send Zig memory layout, pointers, padding or host endian by accident.

For the first happy path, one terminal, one controller, ordinary text, Linux
loopback, attach/input/resize/detach/reconnect. ASCII is an optional narrow
proof, not the fidelity contract. Eventual baseline includes Unicode, colors,
styles, cursor and screen geometry, alternate screen and relevant modes;
graphics, notifications and clipboard are explicitly deferred from this cut.

## Evidence before expanding

First establish a reproducible core version and the exact PTY readiness and VT
observation contract. Then prove the direct headless lifetime, followed by the
small TCP client/server happy path. Exercise the same synthetic PTY/VT workload
through the reference and candidate encodings. Keep measurement instruments
out of accepted runtime architecture. Record at least:

| Dimension | Evidence |
| --- | --- |
| Correctness | Same complete observations, valid revisions, ordered input/resize, child replies without peers |
| Resource limits | Explicit caps on terminal/peer counts, geometry/history, frame bytes, queues and work per turn; exact rejection/cleanup |
| Network | Application and actual TCP bytes in both directions, bootstrap/recovery size, idle traffic, interactive latency and burst drain |
| Runtime | Resident and client RSS/peak allocations, bytes copied, encode/decode CPU, syscalls/wakeups, idle CPU and detached cost |
| Workloads | Shell typing, editor redraw, scrolling, dense colored TUI, wide/combining Unicode, resize, fast producer and stalled/reconnecting peer |

Do not optimize wire bytes in isolation at the expense of tail latency, CPU,
copy volume or canonical service. Set numeric budgets with measurements, then
turn proved limits into enforcement and regression tests. No host expansion or
external listener until the bounded loopback foundation earns it.
