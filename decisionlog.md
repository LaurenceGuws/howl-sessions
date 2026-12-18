# Howl Sessions decisions

This is the short record of product decisions, not a changelog or a description
of the current protocol version. See the README for usage and owning code for
invariants. The longer November–December history, including the retired Flutter
host and prototype measurements, remains at `7355a3a:decisionlog.md`.

## Keep Howl independent

Sessions is a separate, server-first Zig product. The server composes Howl PTY
and VT directly: PTY owns process mechanics; VT owns terminal semantics and
replies. Howl App does not know about Sessions. Old hosts are useful references,
not compatibility requirements. Linux is the working host; iOS is not a
prerequisite for building the foundation.

## Separate endpoint, session, terminal and presentation

A client selects a server. A server owns sessions, and each session owns its
terminals. Terminal IDs are session-scoped runtime identities, not tab numbers
or restart-stable handles. A user caption is shared server metadata; a program
title comes from VT; numbered captions are the UI fallback. Pane layout is not
session state.

One controller owns a terminal's input and resize at a time. Detach, network
loss and a slow display must not stop PTY/VT service. Explicit shutdown and
terminal removal are separate operations. Never replay a mutation or input
after an unknown outcome.

## Keep the transport bounded and access explicit

Start with the account-private Unix listener for ordinary local use. Named
endpoints are client-side Lua configuration, not terminal state. For SSH, the
caller owns an OpenSSH stream through Hopward, not a shared relay or resident.
The SSH Unix route terminates at the server's existing private socket.
Development TCP is loopback, not a replacement for authentication or approval
to expose a listener.

Use bounded binary messages and independent readiness; a slow peer must not
own an unbounded queue. Evaluate both latency and wire cost for remote work
on a keyboard and phone, including reconnect, suspension and mobile data.
Compression, adaptive modes and an external access policy remain undecided.

## Reconnect to the current screen first

Restore a usable current screen before fetching older history. Baseline
fidelity includes Unicode, colours and styles; graphics, host notifications
and clipboard are outside the first fidelity target, not permanently banned.
Read retained primary history on demand from the canonical VT, without
recording a second transcript or treating the inner alternate screen as
scrollback. Do not transfer historical images before control is useful.

Durable session configuration and safe recovery are future product
requirements, not current runtime guarantees. A fresh shell at a known,
still-valid directory is a recovery candidate. Do not replay commands,
infer a safe shell from an escape sequence, or promise that a process,
parser or image cache survives a server restart.

## Keep automation and interactive hosts separate

`hs` is a one-shot automation CLI; `hs-tui` is the interactive Linux host.
Both use typed Sessions operations, never each other's printed output.
Use resource-scoped operations rather than a global terminal namespace.
