# Captain's decisions

## A sibling product, not a canary directing Howl core

Recorded 2 November 2026 from Captain's explanation of the earlier decision.

**Decision:** Howl Sessions owns Server and its supporting modules and hosts.
Server is core to this product family; Flutter is a product host, not a
throwaway canary. Howl's terminal primitives remain independently useful.

**Why:** Server/Flutter bring-up had grown beyond its original canary role and
was influencing the important terminal core. The repository split establishes
a separate scope and responsibility, not merely a new directory for the same
coupling. Core/product are ownership commitments, not claims of release maturity.

## Keep the knowledge; build a readable Flutter host

**Original intent:** relocate the existing owners intact, retain the old Flutter
host as a reference, then develop a fresh host beside it.

The old host contained valuable engineering, but accumulated bring-up paths,
compatibility layers and successive ABI experiments inside large, poorly named
owners. Maintaining those historical alternatives in the active build was not
the intended destination.

**Subsequent decision:** after the extraction and Flutter changes had become
intermixed across many commits, Captain accepted a fresh, slower and intentional
design rather than undoing the migration. The current host is that deliberate
replacement. Its greater readability is useful even though it remains incomplete.

Use the original host and Git history as reference material for established
behaviour, edge cases and lessons. Do not rediscover known constraints needlessly,
but do not restore abandoned ABI versions or compatibility layers just to retain
old bring-up code. Historical reference code does not automatically earn a place
in the maintained build/test graph.

Before expanding the host, establish the current owner and interface for the
behaviour being added. Tests establish particular behaviour, not architectural
quality by themselves. Preserve clear names, small owners and one accepted path.


## Restart around durable Sessions and a small Zig Server

Recorded 10 November 2026 from Captain's design discussion. This replaces the
active architecture described above, not the useful lessons in its history.

**Reset:** Captain removed `mods/` and moved the hosts to `defered_hosts/`.
Those hosts and Git history are references, not a reason to recreate the old
module graph. The new product starts in `howl-server/` with `src/server.zig`,
`src/client.zig`, `build.zig` and `build.zig.zon`. Keep control flow direct and
small. Private helpers do not need sibling-package rights or new abstractions.

**Language and ownership:** use Zig. Server composes Howl PTY and VT directly,
not Instance. Server owns Sessions and terminal lifecycle. A client/embedder
renders locally using Howl's terminal/rendering primitives; Server does not own
fonts, rendering, a canvas layout or platform UI. The exact client VT and wire
representation remains a design question below.

**Session means persistent user configuration:** a Session is a named namespace
of terminals and their remembered state, not a grid of instances on a canvas.
Session configuration survives a resident restart. Terminals can remember their
last CWD and an optional user label. Last-running-command discovery is not a v1
requirement. Live process identity and status remain runtime facts, not promises
that a process survives a resident restart.

**Attachment:** v1 has one attached controller per terminal. It owns input and
resize while attached; a second attachment must not silently steal control.
Detach or network loss releases the attachment without destroying the terminal.
The resident continues PTY/VT service without an attached or responsive client.

**Recovery intent:** Captain's example is a safe fresh shell/readline at a CWD
that still exists. Otherwise show the last-known state with recovery choices.
Do not blindly replay commands or input, claim to restore process memory, or
infer a safe shell from an untrusted terminal escape sequence alone. The exact
safety evidence, persisted preview and recovery choices still need design.

## Explore the transport before building the foundation

**Product north star, in Captain's words:** "captain wants to sit in a van next
to the river and use my iphone and a keyboard to work. how do we make it work."
Evaluate the design as usable remote work: responsive interaction, phone sleep
and reconnect, and costly mobile data. This is not a benchmark-only race.
Captain clarified: "I want to win the domain. pragmatically". Judge actual user
experience, capability and dependability, not smallness or line count alone.

**Settled constraints:** TCP, binary messages, pragmatic source shape and bounded
resources. Mobile data cost matters. iOS hosts cannot depend on background work;
resident progress and terminal correctness cannot depend on a mobile client
continuing to parse, answer queries or acknowledge output while suspended.

Captain's framing was: "tcp, binary, pragmatic 'oh shit vt state is heavy, make
it light over the wire' codec" and "vt is heavier on the wire than pty". Treat
that as the design problem, not evidence that a particular codec has won.

**Candidates, not decisions:** compare a compact PTY stream with client-side VT,
VT state/update transport, and the minimum recovery state each needs. Server VT
ownership, terminal replies, resize ordering, disconnect/reconnect and coherent
client rendering need one explicit authority. Lazy VT history is an open
question; do not assume either whole-history transfer or complete-history
retention is required. Do not recreate the deleted client-render compatibility
stack while exploring these alternatives.

**Exploration scope:** update this record first, then use Comrade to challenge
and compare concrete designs. Prototype only to answer a named question. No
implementation foundation or deployment has been accepted by this exploration.
Read TigerStyle and examine high-level work and ownership before micro-optimizing.
Bound the exploration and record findings, rejected approaches and source shape.
Use supported usage reporting to manage the remaining weekly budget; do not
inspect proprietary provider implementation or authentication traffic.

**If Howl VT needs a patch:** Captain explicitly requires a beta branch. Record
its purpose and lifecycle; do not create worktrees or quietly move accepted Howl
main. A proposal or experiment is not permission to release or deploy it.


## Start with current text, history on demand, and a loopback first slice

Recorded 11 November 2026 from Captain's follow-up.

**Return experience:** current text must return after the phone disconnects or
sleeps. Older history is fetched when needed, not transferred wholesale before
control becomes useful. Reconnect need not restore a previously viewed image or
send a scrollback full of historical image payloads. Images do not need durable
long-term storage across a resident restart. These choices do not decide whether
text previews or history survive a resident restart; durable Session configuration
remains the existing commitment, not process or parser restoration.

**Initial scope:** Captain approved trying the initial Server slice and a
loopback-only route. Existing hosts do not need updating. No externally reachable
listener, host rollout or deployment is approved by this step. The first code
proves a direct PTY/VT lifetime and bounded headless service without depending on
a client. It does not yet implement a listener, attachment, input, persistence,
a current-view codec or a new client.

**Still open:** compact visible-state delivery and continuous normalized drawing
remain alternatives. Current text and on-demand history are user outcomes, not a
selection of a wire representation. Do not infer that repaint followed by raw
PTY continuation became valid, or expand the checkpoint beta automatically.


## Baseline fidelity and a development-only transport

Recorded 11 November 2026 from Captain's numbered answers to
`MORNING-DECISION-BRIEF.md` in the `design-first-20261110` workstream.

**1. Cold return:** the original question was whether current view and usable
control come first, with old history only when requested. Captain answered
"sounds fine". This accepts that return experience, not a choice of A, B or C.
It reinforces current text first and history on demand above.

**2. Fidelity is baseline:** Captain said "everything besides
graphics/notifications/clipboard are baseline", including foreground,
background, Unicode, ASCII and styles such as underline style and bold.
Those examples do not narrow the promise to the tiny presentation subset in
the measurements. Preserve the other terminal/display semantics required by
that baseline; do not silently discard unsupported state or claim full
coverage from the existing proofs.

Captain permits ASCII-only as a possible first implementation step, following
the earlier direct-local optimization sequence: first make ASCII fast, then
widen covered state. That is optional staging, not a decision to reduce the
baseline permanently or to choose the ASCII-only route now. The canonical
server VT retains its full semantics while a transport slice is qualified.
Graphics, notifications and clipboard are outside this initial fidelity
baseline; this does not remove them from the eventual product.

**3. Operating conditions and security:** Captain expects more than one codec
operating mode may be needed. Loopback-like links favor throughput and latency
over data volume; phone mobile data needs constrained bandwidth optimization.
Runtime wire calibration is a likely future need, not an accepted adaptive
mechanism or permission to build one immediately. Captain also called doing
none of that the simplest route and concluded: "for the time being treat it
like a dev server". Keep that immediate scope separate from the longer-term
performance direction; the mode policy, bounds and calibration method remain
open.

Device flow or PKCE over TLS, possibly using cloudflared, were possibilities,
not a selected authentication or deployment design. Captain expressed doubt
about wanting cloudflared. No secure-route candidate was selected by this answer.
The previously accepted loopback-only scope remains in force: do not infer
permission for an externally reachable plain TCP listener, host rollout,
deployment or security-setting changes from "dev server".

**What this decides:** richer non-graphics fidelity is now the baseline for
judging the candidates. Existing A/C measurements cover only a limited text
subset; the B checkpoint proof also excludes required state. Their old rankings
remain narrow evidence, not a full-baseline winner. A, B and C remain design
candidates. This decision record does not authorize additional implementation,
dynamic codec switching, automatic calibration or expansion of the VT beta.

## December clean foundation and server-first direction

Recorded 14 December 2026 following Captain's successor intake.

Captain wants a pragmatic, idiomatic foundation and a deliberate investment in
Server design, network optimization for terminal payloads, and runtime footprint
around the network. The iPhone update made sideloading impractical without paying;
no iOS development route is a prerequisite now. Start with the simple happy path
rather than resurrecting a host matrix.

The clean checkout retires the November implementation and all deferred host,
packaging and CI roots. Preserve Git history, the prior decision log and the
verified December 12 unpublished source recovery record. The temporary retirement
shelf is not maintained product source. No runtime is installed or changed.

Retain the enduring PTY/VT boundary, TCP/binary direction, single-controller
intent, detached progress and current-view-first return experience. The candidate
single-writer readiness loop, Linux reference client and proposed payload
comparison in README.md are starting hypotheses, not accepted protocol choices.
No new wire compatibility, compression policy, storage engine, deployment or
external access design is selected. Establish exact current core pins and prove
the happy path before expanding.

## Caller-owned named routes

The Linux CLI reads one explicit Lua route catalog and calls the published
Hopward stream module for the selected route. The CLI owns the attachment
lifetime: wire code borrows the descriptor, and the caller closes the
descriptor and, for SSH, the owned OpenSSH process. No loopback proxy or
Hopward resident is involved. Direct TCP, private Unix, and operator-created
StreamLocal forwarding remain independent paths. OpenSSH -W carries TCP only
and does not change server authentication or listener admission.

## First named local lifecycle

Name a foreground server in a private per-account runtime directory and
use its exact Unix socket as the registry. The listener is reserved before
launching the child. The server owns the child and socket; attach only
borrows a view/input lane. List and stop exchange bounded management
messages on same-account named sockets without claiming that lane.
Explicit stop preserves the separate shutdown path from peer disconnect.
No PID-file signalling, detached daemon manager, TCP management,
automatic stale reclamation, or restart persistence is introduced.

## Separate the ownership hierarchy from attachment

Client endpoint selection, server session ownership, and PTY/VT ownership
are separate. The server owns a bounded session collection, with bounded
terminal collections scoped to each session. Terminals keep their address
when an index grows. The existing foreground wire loop borrows the one
bootstrap terminal from that model; it does not advertise multi-terminal
service or restart persistence. Keep client endpoint config independent of
session and terminal selection.

## Terminal identity is independent of tab position

Terminals receive increasing numeric IDs from their server. Each session
keeps an ordered membership list; removing an entry preserves the order
and IDs of its peers. Tab numbers are derived from positions, not unique
names or control targets. The previous mandatory terminal name is retired.
When inventory is exposed, a shared optional caption override belongs to
the server; the program title remains owned by VT. No caption or inventory
protocol is introduced with this identity change.

## Select attachments by server-issued terminal ID

Inventory and attachment use the same endpoint selection. Wire version seven
adds an eight-byte terminal selector to each attachment hello; zero keeps the
default behavior. A missing explicit ID has its own refusal and never falls
back to the bootstrap terminal, even when a controller is already attached.
IDs still belong to a single server run, not a tab position or a restart-stable
handle. This change does not add another PTY to the foreground reactor.

## Service each live terminal on one foreground readiness loop

Bootstrap one session with a bounded number of PTYs running the supplied argv.
Attach state belongs to each terminal entry, and the reactor polls each PTY and
its attachment independently. One SIGCHLD descriptor is a wakeup, not a
terminal identity: on a wake, ask every owned PTY for its status. Drain a
terminal's final output and watch before removing it; other IDs, children
and attachments stay intact. The last retired child supplies the foreground
exit status. No runtime spawn API, daemon, or remote rollout is introduced.

## Open a terminal over local management

`new` sends a fixed request with no executable or arguments. The normal
private Unix management listener starts the server's existing startup argv
in its sole live session, allocates a fresh ID, and returns one typed receipt.
A failed launch or full session leaves inventory and existing attachments
unchanged. No replay occurs on unknown outcome. The child inherits the
original signal mask; after launch the reactor restores its mask and
checks every PTY for exits that raced the launch. The current PTY package
confirms exec synchronously, not by waiting for the program to become
interactive. Arbitrary client commands and routed creation remain out of scope.

## Give sessions their own management commands

The local session commands list, create, rename and remove sessions. Create
starts empty, rename preserves the terminal IDs and live peers, and remove
refuses nonempty sessions. Explicit empty sessions remain addressable after
the bootstrap PTYs exit. The server drains pending receipts before exiting
when its final session is removed. All mutations stay on account-private
management sockets.

## Manage terminals inside their session

Retire the ambiguous top-level creation verb and its obsolete wire tag.
Use `session terminal ls/new/rename/rm` with an explicit session name.
Terminal mutation also verifies the ID belongs to that session. Rename only
changes the shared optional label; clearing it uses the current VT title
and tab position. Removing a terminal detaches its peer and closes its own
child without affecting other terminals or named sessions. Keep the same
bounded local mutation lane and inventory source.

## Drive keystrokes without a TUI

Only the Sessions CLI touches the foreground local TTY. Forward immediate
input, reserve Ctrl+] then d for detach, and restore terminal state on normal
return and handled signals. Keep piped input byte-for-byte and the existing
plain snapshot display. No GUI, wire change, or upward dependency into Howl.

## Resize the terminal during a foreground drive

Use the existing attachment-fenced resize request on the duplex stream.
Measure initial geometry and then sample on SIGWINCH, retaining only the
latest valid size while a control receipt is pending. Use the existing grid
budget and send no geometry for pipes or zero-size observations. One-shot
resize and duplex resize share the same PTY/VT transaction. No change to
the snapshot format or the display implementation.

## Paint interactive drive in the local alternate screen

Keep the plain snapshot stream for redirected output. On an ANSI controlling
terminal, enter the alternate screen only after receiving a valid grid.
Repaint in place and place the local cursor from the snapshot. Leave the
alternate screen on normal and handled error paths without changing the
remote alternate buffer or shell scrollback. The view remains text-only.

## Keep the CLI one-shot and scope terminal IDs to a session

Remove the interactive attach command and its CLI-only TTY renderer, watch,
escape handling and job control. The server's bounded watch and duplex paths
remain available to future downstream hosts. The CLI shows a plain screen
or sends a literal chunk or resize with one receipt. Every operation selects
a named session first, then a terminal ID allocated by that session. Separate
sessions may each have ID 1; a missing session or ID never falls back.

## Bound combined input to a terminal incarnation

The local JSON plan validates before writing, executes on the readiness loop
and survives the submitting CLI. Only one plan holds keys per terminal.
Use the published VT's key/mouse encoding; a mode-suppressed event is not a
PTY write. Keep active logical holds, completed/write counts and one final
receipt. Cancel only on an exact incarnation and plan ID, then release keys
in reverse order. A dead terminal or timed-out write is not a replay cue.

## Keep button holds in the same input plan

Button edges use the plan's cell position and live VT modes. Validate at
most one held button with a matching release, and use the held identity
for drag reports. Cancellation releases the button at the last admitted
position before unwinding the keyboard. Receipts distinguish cleanup writes
from ordinary steps. A release that can no longer be represented is unknown,
not silently reported as delivered.

## Let the default server start without a bootstrap session

A bare server binds the same local management socket but owns no session or
PTY until the caller creates them. It remains available when inventory is
empty. Its default on-demand command is `/bin/sh -i`; a zero terminal count
can set a different command without launching it. Explicit bootstrap mode
retains its existing child status and lifetime. Named and configured
listeners still bootstrap because the CLI's session management addresses
the default socket.

The staged input pipeline was also dogfooded with Neovim: a 12-cell divider
drag moved measured split widths from 40/39 to 52/27.

## Shorten the local client without changing the wire

The staged client is `hs`; the server stays `howl-session-server`. Session
creation, rename and removal are root commands. `ls` lists sessions, or
terminals with `-s`. `term` manages terminals inside an explicit session,
and `input` remains separate. Named remote reads use `--server` consistently.
Do not keep the old nested grammar as a parallel command surface.

## Open named SSH Unix servers without a local relay

A Brommer build finished across forward loss and its result was recovered
without replay. Recovering the forward by hand was the friction. Use
**ssh+unix://ALIAS/absolute/socket** to open one command-owned OpenSSH stdio
channel through Hopward. Older notes describe the previous TCP-only wrapper,
not the Unix form now qualified. No listener, multiplexing, control replay,
server admission change or new wire message is needed.

## Read scrollback without attaching or recording a second transcript

Expose a separate read for the tail of already-scrolled primary rows in
the VT's bounded retention. Preserve UTF-8 and visual row order without
emitting terminal controls. Bound both row count and reply bytes, hold no
controller slot, and limit history reads to the account-private Unix
listener. Do not read the alternate bank or imply durable recording.

## Give the interactive host its own executable

Use an independent Linux TUI to exercise the existing duplex path before
designing a richer host. The picker consumes typed inventory, not CLI text.
Use the same terminal IDs, one controller, resize receipts, and explicit
detach; a new attachment observes the same PTY. The automation CLI remains
one-shot. Start with local text and cursor rendering, no style-wire change,
and no dependency from Howl App to Sessions.

## Carry typed style runs in the snapshot

Capture a small SGR subset from the canonical VT grid. Encode a bounded
style change before a cell only when its style changes. Rebuild local SGR
from validated fields; never forward an application's terminal controls.
Keep indexed/default colours owned by the local terminal, and keep the
automation CLI plain text. Wire v9 intentionally requires matching binaries.

## Keep terminal bells local to VT

Readline emits BEL when Backspace hits the start of its line. The Sessions
server consumes the exact bell occurrence and continues processing the PTY;
there is no sound, client notification, or reply. This policy does not grant
or acknowledge other host requests. The wire is unchanged.

## Refuse clipboard access without closing a session

A headless Sessions server does not own the local clipboard. Ignore OSC 52
writes and return an empty response for OSC 52 queries. Refuse Kitty
clipboard requests through VT's typed refusal, without forwarding requests,
accessing a clipboard provider, or changing the Sessions wire.

## Treat window requests as virtual-terminal operations

Answer CSI 19 t from the terminal's canonical rows/columns, not a physical
monitor or guessed client geometry. Decline queries for desktop window
state, position, and icon title. Ignore requests to mutate the desktop
window or PTY size; attached client resize admission remains authoritative.
No Sessions wire change or desktop capabilities are added.

## Put inventory under the matching CLI resource

Sessions and terminals each offer a discoverable ls alongside their other
commands. Keep the existing top-level session shortcuts, but retire the
overloaded ls -s form in favour of term ls -s NAME. Both inventory commands
keep named-server selection, output format and the existing wire.

## Admit the full measured Howl terminal grid

Home's Howl terminal was 45 by 213; a 4,096-cell cap silently requested only
19 rows. Admit 16,384 cells with the existing 512-cell axis limit. Full
styled snapshots remain byte-bounded and one stays in flight per peer.
Reject an oversized local viewport explicitly before attaching or when
resizing; leave the terminal running. The expanded admission uses wire v10.

## Carry cursor appearance with the visible snapshot

Wire v11 carries typed block, underline, bar or no cursor, and independent
visibility and blink. The TUI emits local cursor-style controls only when
the visible shape or blink changes. Leaving the alternate screen restores
the local terminal's configured cursor style instead of leaving a remote
program's setting behind. No terminal queries or raw escape forwarding.

## Answer color preference from the virtual terminal

Resolve CSI ?996 n from the virtual terminal background using Howl's luma
threshold. This does not query a connected client's desktop theme. Consume
requests without a reply when Sessions owns no provider or UI to apply
them; keep the exact typed reply path for requests that require one.
No Sessions wire change.

## Keep interactive paste separate from ordinary keys

Capture local bracketed-paste markers across reads and forward one bounded
UTF-8 paste request. Only the server checks whether the child actually
enabled bracketed paste and frames the complete slot. Disabled mode,
oversize or invalid control characters do not degrade to raw input. Disable
the local paste reporting we enabled on exit, and never replay a request
with a lost receipt.
Wire v12 adds a duplex paste action; the automation CLI's literal send is
unchanged.

## Clean up the foreground listener on controlling-terminal hangup

Register SIGHUP with the existing shutdown pipe before binding. Closing the
outer PTY follows the same server cleanup as SIGINT and SIGTERM, stops owned
children, and unlinks only the exact bound Unix node. Startup still refuses
to adopt or replace an existing pathname, live or stale. The wire is
unchanged.

## Make interactive history a read-only viewport

Ctrl+] s selects a styled VT history page; Page Up/Down request another
page and Escape resumes live output. Positive offsets freeze delivery until
another view request, without pausing the PTY or retaining a second
transcript. Offsets clamp to retained primary rows and alternate screens
expose none. View frames reuse the one outstanding snapshot credit and
sequence independently of canonical VT revisions. This is a private Unix
duplex operation. The automation text dump is unchanged. Wire v13.

## Route page keys using the inner terminal's active screen

Wire v14 snapshots identify the active bank and whether the attachment
can browse retained rows. Page Up browses history only when available;
Page Down returns to live at the bottom. Alternate-screen apps keep both
keys. The server rechecks positive offsets against the current VT and
resumes live delivery if history becomes unavailable while browsing.
The outer host's alternate screen is not a routing signal.
