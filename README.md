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

    zig-out/bin/howl-session-server

It prints the endpoint and waits with no sessions or children. In another shell:

    hs new work
    hs term new -s work
    hs show -s work -t 1

On-demand terminals use `/bin/sh -i` by default. Start with
`howl-session-server --terminals 0 -- /usr/bin/bash` to choose a different
command without creating a bootstrap terminal. An empty-start server keeps
listening even when all sessions are removed; use `hs stop` to end it.

Supplying `-- /absolute/program` without a terminal count explicitly boots
one terminal in `default`. Use `--terminals 2` before `--` for two PTYs with
the same command (up to 16). Bootstrap mode exits with the last retired
child's status once there are no sessions. SIGINT/SIGTERM release all
children in either mode. An alternate listener selected with
`--config server.lua` or `--name NAME` still requires bootstrap mode.

The command-line client performs one operation at a time, without changing
your local TTY or using the alternate screen:

    hs show -s default -t 1
    hs send -s default -t 1 --input "$input_bytes"
    hs resize -s default -t 1 --size 30x100

`show` prints one plain-text view. `send` queues literal bytes, with no
added newline, and reports admission rather than command execution.
`resize` reports only after the PTY and VT both accept the new geometry.
Neither mutation replays when its receipt is lost.

    hs scrollback get -s work -t 1 --lines 80

**scrollback get** prints rows that already left the primary screen, oldest
first within the selected tail. Each terminal retains up to 256 rows in
memory; the command defaults to 100 rows and has a 64 KiB reply limit.
It takes no attachment and works with account-private Unix servers, including
named servers reached over SSH. It is refused on the development TCP listener.
Use **show** for the visible grid. While the alternate screen is active, the
pinned VT does not expose primary scrollback; the command reports that
explicitly. This is not raw PTY logging or persistence.

Wire version 14 requires a session name and an ID within it before admitting
an attachment or any mutation. The bounded server watch/duplex paths remain
available to downstream transport clients, but the one-shot **hs** does not
expose them.

## Interactive Linux host

Run `hs-tui` to open one full-screen pane with an unattached picker, even
if no server is running.
It offers the default local socket and the named entries from the same
Lua server catalog as `hs`. You can override that file with `--config PATH`.
Only selecting a server opens a connection. If it is unreachable, choose
another one or retry it explicitly.

On a running management-enabled private Unix server, enter `s work` to
create a session, then `t work` to open a terminal in it. Select a terminal
number to attach; `b` returns to the server picker. No commands invoke
the CLI. A selector pair like **hs-tui -s work -t 1** still attaches directly
to the default local server and skips the picker.

Type normally and resize your local window. The virtual terminal uses the
full local grid up to 16,384 cells and 512 rows or columns. Above that limit
the attachment ends without stopping the terminal; shrink and reattach.
Press **Ctrl+]**, then **d**, to detach without ending the shell. The pane
returns to the selected server's picker without leaving the alternate screen;
a direct attachment exits. Press
**Ctrl+]** twice to send one literal Ctrl+].

The interactive host requires a foreground TTY. The workspace owns the alternate screen across attaches and detaches.
An attachment renders the current grid and cursor there,
with default, indexed and RGB colours, bold, dim, italic, underline, reverse
video, and strike. The cursor follows the application’s shape, visibility and
blink intent; detaching restores the local terminal’s configured cursor style.
The host requests bracketed paste from the local emulator. A complete
UTF-8 paste is sent as one request, up to 4,084 bytes, and admitted only
when the target application has bracketed paste enabled. Oversized or
refused paste is not sent as keystrokes; the terminal stays alive.

Page Up browses retained primary-screen history. Page Down at the bottom
or Escape returns to live output. The child keeps running while you browse.
On the inner alternate screen both page keys go to the app; with no
retained history, Page Up stays live and goes to the app. The CLI's plain-text
scrollback command remains separate. Images, custom palettes, and alpha
are out of scope. Style is typed snapshot data, not escape-sequence replay;
`hs show` remains plain text. Use the same build of all three binaries. The underlying terminal
outlives the host. Howl App and the **hs** automation CLI stay independent.

## Local input plans

`input run` reads a JSON array on stdin, validates every step, and returns
after admission. The single terminal-owned plan keeps running after that
CLI exits. For example, hold Ctrl across a drag:

    hs input run -s default -t 1 <<'JSON'
    [
      {"op":"key_down","key":"ctrl"},
      {"op":"button_down","button":"left","row":2,"col":3},
      {"op":"move","row":4,"col":6},
      {"op":"wait","ms":100},
      {"op":"button_up","button":"left"},
      {"op":"key_up","key":"ctrl"}
    ]
    JSON

Positions are zero-based terminal cells. `move` takes both coordinates;
`button_down` and `button_up` can use the last position in the plan or take
an explicit pair. Left, middle and right are supported, with one held mouse
button per plan. A click is down/up; a drag is down/moves/up. Howl VT encodes
edges according to the child's live modes. Unsupported pixel-mode mouse
coordinates are refused, and legacy modes may report fewer events than
the plan processes.

`hs input status -s default -t 1` reports the incarnation, active
plan, and one previous receipt as JSON. `processed` counts steps finished;
`written` counts steps with direct bytes drained to the PTY. The held keys and button
describe the plan's logical input, not app state. `cleanup_written` counts
separate cleanup edges written to the PTY. An in-flight chunk is
marked pending, not counted as written. Cancel with
`input cancel -s default -t 1 --incarnation N --id PLAN_ID`; the server
releases a held button at its last position before releasing keys. It won't
cancel a replacement terminal or newer plan.
A write deadline reports `unknown` and blocks new plans on that terminal;
do not replay an uncertain action. Status and receipts are memory-only and
expire with that terminal. The CLI smoke uses Python 3 for the PTY canary.

## Select a server

**ls** and the one-shot commands use the same endpoint selection. Omitting the server opens the private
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
        -- A private Unix listener on the SSH host; no local forward to set up.
        remote = "ssh+unix://brommer/run/user/1000/howl-sessions/private.sock",
        -- A direct loopback development listener on this machine.
        dev = "tcp://127.0.0.1:4712",
      },
    }

    hs ls
    hs ls --server office
    hs show --server office -s default -t 1
    hs show --server lab -s default -t 1
    hs show --server remote -s default -t 1

The CLI copies and validates the configured endpoints, then closes Lua.
An unknown name is an error. There is no scan or fallback. **ls** reads
one inventory, which may legitimately be empty. It never takes control
of a terminal.

Hopward opens one SSH stdio stream per command for either SSH URI. Use a
configured private Unix listener for **ssh+unix**, and an OpenSSH client that
accepts **-W /absolute/path** (verified with 10.6p2). The path is on the SSH
host, not the client. OpenSSH uses the usual host-key and authentication
settings, or the explicit absolute **--ssh-config** file. No local
forwarding socket, TCP listener, resident, retry or replay is created.
The next command starts a fresh connection. If a control acknowledgment is
lost, inspect the terminal before deciding whether to repeat the command.

Server admission does not change. Configured listeners accept inventory and
one-shot terminal operations, not **stop**, session/terminal management or input
plans. **unix://** can still connect to an operator-provisioned StreamLocal
socket on this machine. Loopback TCP remains an unauthenticated development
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
numeric IDs unique within their session's lifetime, not required names. A session
keeps terminal order, so tab positions can compact after a removal without
changing any surviving ID. Disconnect releases an attachment, not the
terminal.

Use the numeric ID in the first column of `ls`, not the tab number or
caption. Two sessions can each own terminal 1. Selection never falls back to
another session or a different terminal. A rename preserves the session's
terminal IDs; deleting and recreating a session starts a fresh ID namespace.

The foreground entrypoint can start empty or explicitly bootstrap one session.
When a child exits, its terminal is removed after output and any final
watch view drain. The remaining tabs compact without changing IDs and can
be driven or watched independently. Session management does not require new Lua keys.

## Local lifecycle and inventory

Run the default server in the foreground, then use **ls**, **show**, **send**,
**resize**, or **stop** from another shell. One-shot requests leave the server
and child running. **stop** asks that server to shut down even while another
client is watching. It does not run a PID-file kill.

**howl-session-server --name NAME** can still launch a separate foreground
development server under **$XDG_RUNTIME_DIR/howl-sessions/NAME.sock**.
Name those endpoints explicitly with unix URIs to inspect or attach to
them; neither command scans their directory. **stop NAME** still addresses
that exact local development socket. A duplicate name is refused before
starting a child, and no socket owned by another process is reclaimed.

List or manage sessions:

    hs session ls
    hs session new NAME
    hs session rename NAME NEW_NAME
    hs session rm NAME

The existing top-level `ls`, `new`, `rename` and `rm` are shortcuts. Renaming
a session preserves attachments; removal requires an empty session.
A session created explicitly
can remain empty; the bootstrap session still retires on its last terminal.
In bootstrap mode the server exits when it has no sessions left; in empty-start mode it stays available.

Within a session (use `hs term ls -s NAME` instead of the old `hs ls -s NAME`):

    hs term ls -s NAME
    hs term new -s NAME
    hs term rename -s NAME -t ID LABEL
    hs term rm -s NAME -t ID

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
  and the **hs** CLI. It uses Lua for explicit route config, but
  does not compile or link the server, PTY or VT, or resolve those dependencies.
- The top-level build stages both owner artifacts and runs their checks,
  repository audit, and private Unix, owned route, and two-terminal lifecycle smoke tests.

Run **zig build check test** at the checkout root or an individual build root.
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
