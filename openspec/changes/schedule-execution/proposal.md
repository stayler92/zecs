# Proposal

## Why

Once `World` is separated into pure columnar state (in `world-architecture`), games still need a framework for configuring how systems execute over that state across different cadences (fixed-step sim, per-frame update, render, networking, audio) and across both single-threaded (WASM, TUI, deterministic tests) and multi-threaded (desktop, multi-core server) targets without risking data races or iterator invalidation.

Introducing compiler-enforced system parameter views, a comptime dependency/conflict analyzer, and an encapsulated dual-backend `Schedule` executor makes system parallelism safe by construction while keeping the caller/platform in control of the main loop.

## What Changes

- Add compiler-enforced system access views (`Read(T)`, `Write(T)`, `Query`, `QueryExclude`, `Group`, `EventReader(T)`, `EventWriter(T)`) where `Write(T)` permits value mutation only (excluding `insert`/`remove`/`clear`) so structural data races are prevented at compile time.
- Support stateless systems (`pub fn run(...)`), stateful systems (`pub fn run(self: *@This(), ...)` with optional `init`/`deinit`), exclusive `*World` systems (serialized alone for immediate structural mutation), optional typed `RunCtx` parameters (e.g. `dt`, `alpha`, `*Frame`), and optional `pub const thread_affinity = .main_thread` declarations.
- Add comptime `ConflictGraph` analysis that reflects each system's parameter types at compile time, expands `FullOwning` groups to their underlying stores, resolves read/write conflicts in declaration order, prunes redundant transitive edges, and rejects intra-system aliasing conflicts (e.g. requesting `Write(T)` and `Read(T)` for the same store in one system) at compile time.
- Add `Schedule(World, RunCtx, Stages)` with named stages and automatic inter-stage sync points that commit atomic entity reservations, flush per-system `Commands` buffers, and merge per-system `EventWriter` buffers into `World` `EventQueue(T)` singletons in deterministic system declaration order.
- Add two cleanly encapsulated execution backends behind an internal executor boundary consuming the same comptime `ConflictGraph`:
  - `runSingleThreaded(&world, ctx)`: zero-thread, zero-atomic inline execution in declaration order (works on WASM, TUI, and unit tests without `std.Io`).
  - `runMultiThreaded(&world, ctx, io)`: stack-allocated atomic-countdown Task DAG runner built on Zig 0.17 `std.Io` (`std.Io.Group`), with continuation chaining, `.main_thread` affinity execution on the calling thread, and clean first-error propagation without dangling task state.
- Upgrade `examples/movers.zig` and `examples/render_observer.zig` to use `Schedule` + `FixedClock` + `EventQueue`, demonstrating multi-schedule orchestration (fixed sim + read-only render with `RunCtx`) and both single-threaded and multi-threaded execution.

## Capabilities

### New Capabilities

- `system-access`: Compiler-enforced typed system parameter descriptors (`Read`, `Write`, `Query`, `QueryExclude`, `Group`, `EventReader`, `EventWriter`, `*Commands(SubsetStores)`, `*World`, `RunCtx`, stateful `self`, and `.main_thread` affinity).
- `schedule-runtime`: Comptime `ConflictGraph`, multi-stage `Schedule(World, RunCtx, Stages)` with deterministic sync points, and encapsulated `SingleThreadRunner` and `TaskDagRunner` execution backends.

### Modified Capabilities

<!-- None: builds additively on top of the pure-data World, Commands, EventQueue, and FixedClock primitives introduced by `world-architecture`. -->

## Impact

- **Prerequisite change**: Depends on `world-architecture` (`World(Config)`, hook-free `FullOwning` groups, `EntityReserver`, `Commands(SubsetStores)`, `EventQueue(T)`, `FixedClock`, `MergeStructs`).
- **New modules**:
  - `src/schedule/access.zig` (`Read`, `Write`, `Query`, `QueryExclude`, `Group`, `EventReader`, `EventWriter`, `ThreadAffinity`, parameter reflection helpers)
  - `src/schedule/conflict_graph.zig` (comptime bitset conflict analyzer, transitive reduction, debug plan formatting)
  - `src/schedule/executor.zig` (encapsulated `SingleThreadRunner` and `TaskDagRunner` using Zig 0.17 `std.Io`)
  - `src/schedule/schedule.zig` (`stage`, `Schedule(World, RunCtx, Stages)`, per-system command/event staging, sync points)
- **Modified files**: `src/root.zig` (export schedule & access primitives), `examples/movers.zig`, `examples/render_observer.zig`.
- **No external dependencies**: Multi-threaded execution uses Zig 0.17's standard `std.Io` interface (`std.Io.Threaded`, `std.Io.Group`, `std.testing.io`).
