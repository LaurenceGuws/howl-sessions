# Howl Sessions

Read README.md for the current product direction and decisionlog.md for accepted
and historical decisions. Old source is reference material in Git, not a
compatibility obligation. Do not restore retired hosts or package graphs.

## Authority

- Howl Sessions owns the resident, named Sessions, terminal lifetime, attachment,
  persistence policy and transport. Compose Howl PTY and VT directly.
- Howl PTY owns process/descriptor mechanics; Howl VT owns terminal semantics,
  input encoding, replies and canonical state. No Session or network policy in
  either. Local Howl remains independent. Do not patch Howl main for Sessions.
- The client owns presentation and local interaction. No client or network
  readiness can delay canonical PTY/VT progress. One controller per terminal;
  loss of attachment never implies process destruction.
- The first proof is Linux and loopback only. iOS and other application hosts,
  external listeners, authentication/deployment and durable recovery are not
  prerequisites for it. Do not change installed services or host configuration.

## Engineering

Use the exact tracked Zig from PATH. Favor direct, idiomatic Zig, explicit
ownership, finite resource budgets, typed failures and precise cleanup. One
implementation path; no generic framework, compatibility lane or speculative
package split. Bound work per ready owner as well as retained bytes and counts.
No periodic polling or idle work without a concrete requirement. Measure both
network efficiency and the runtime cost of producing and consuming it.

Keep transport outside VT. Do not serialize native structs, retain VT borrows
across mutation or socket I/O, or make a slow peer an unbounded memory owner.
Prove hostile framing, cancellation, stale identity, partial I/O, fairness,
allocation failure and cleanup as the corresponding capability is introduced.
Prototype only a named question; scratch belongs to the active Workstream.

Accepted core dependencies must be immutable published packages with exact Zig
hashes. A source-only comparison must pin its exact source outside the accepted
build and must not edit another owner's checkout or package cache. Create
independent package/version boundaries when they buy actual consumption, not
for private helpers. When code exists, maintain one root check/test graph and
Git-owned zig-audit gate. Do not weaken coverage for convenience.

Work on main, preserve unrelated edits, no worktrees or branches without Captain
approval. Commit and push coherent accepted checkpoints; verify the remote ref.
Format Zig, run applicable tests/check/audit, and git diff --check before
checkpointing. Do not call a documentation-only reset a compiled release.
