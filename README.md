# Howl Sessions

A small, exceptionally efficient resident terminal server and client protocol,
composed from Howl's independently usable PTY and VT. The eventual product is
remote terminal work with good interaction latency, cheap mobile data and
reliable return after disconnection. Linux loopback is the first development
route. iOS is deferred because the operator currently cannot sideload freely.

## Current checkpoint

December 17, 2026: the local Linux headless proof composes released Howl PTY
`0.1.7-dev.1` and Howl VT `0.1.12-dev.1` with immutable Zig package hashes.
From this checkout, on Zig 0.17.0:

```sh
zig build check test
```

`src/Terminal.zig` owns the child PTY and canonical VT together. It completes
only when both the child has exited and the PTY output is drained. The master
is watched for readable output even when a reply is waiting for write capacity.
When the write side closes, count replies still in VT and keep draining output.
SIGCHLD wakes the loop,
but the PTY remains the sole child authority. A timeout does not destroy the
terminal: the caller can resume service or release it explicitly.

The native tests at the bottom of `src/Terminal.zig` run synthetic children to
check clientless replies, ordered replies under pressure, final output after
hangup, both orders of exit and EOF, timeout and failed launch cleanup. The runner
is single-threaded. No resident, listener, client, release or deployment is
claimed. Historical source remains in Git; November's unpublished experiment
has a separate verified recovery record. See decisionlog.md for prior decisions.

Howl's local application is independent. Howl Sessions does not own VT parsing,
fonts, rendering, a local desktop or process primitives. It owns when terminals
are created, attached, detached, serviced, recovered and destroyed.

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
