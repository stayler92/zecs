# Design

## Context

See `proposal.md` for motivation. This change layers cleanly on top of `world-architecture` (pure-data `World(Config)`, hook-free comptime `FullOwning` groups, atomic `EntityReserver`, subset-typed `Commands(SubsetStores)`, `EventQueue(T)`, and `FixedClock`).

In Zig 0.17.0, `@typeInfo(Fn).@"fn".param_types` provides comptime parameter reflection, `@typeInfo(Struct).@"struct"` uses SoA arrays (`field_names`, `field_types`, `field_attrs`), and standard library concurrency uses `std.Io` (`std.Io.Threaded`, `std.Io.Group`, `std.Io.Event`, `std.Io.Mutex`, `std.testing.io`) rather than legacy `std.Thread.Pool`.

## Goals / Non-Goals

**Goals:**
- Enforce Read/Write and Value-vs-Structural mutation boundaries at compile time via lightweight typed system parameter views (`Read`, `Write`, `Query`, `QueryExclude`, `Group`, `EventReader`, `EventWriter`, `*Commands(SubsetStores)`, `*World`).
- Compute the full stage conflict graph, intra-system aliasing checks, and transitive edge reduction 100% at comptime.
- Encapsulate all multi-threaded concurrency machinery (atomic countdowns, main-thread affinity queue, `std.Io.Group` dispatch, error capture) inside `src/schedule/executor.zig` behind a narrow internal boundary so `World`, `System`, and `Schedule` stay clean and easy to reason about.
- Achieve zero per-tick heap allocations in the dispatcher and deterministic declaration-order command flushing and event merging across both `SingleThreadRunner` and `TaskDagRunner`.

**Non-Goals:**
- Dynamic runtime system registration or runtime schedule graph mutation (all schedules are comptime-known).
- Intra-system `parallelFor` chunking (can be added as a small helper on top of `std.Io` later without affecting `Schedule` or `ConflictGraph`).
- Engine-owned main loops or platform window/GPU/audio/network backends (caller/platform owns the loop per agreed 4A design).
- Explicit `.before()`/`.after()` ordering overrides across arbitrary systems (declaration order within stages + explicit stage boundaries cover deterministic ordering simply; can be added later to `ConflictGraph` without changing the executor).

## Decisions

### D1: Concrete type-tagged system access descriptors (`src/schedule/access.zig`)
- **Choice**: Because Zig cannot reflect parameter types of a generic `fn(anytype)` (`param_types[i] == null`), every access descriptor is a standalone concrete comptime-generated wrapper struct carrying a `pub const zecs_access_kind` marker, completely decoupled from any specific `World` type:
  - `Read(T)` / `Write(T)` (and `ReadField(.tag, T)` / `WriteField(.tag, T)`): wrap `*const SparseSet(T)` / `*SparseSet(T)`. `Write(T)` exposes **value-only** methods (`get`, `getMut`, `values`, `valuesMut`, `entities`, `contains`, `count`) and intentionally omits `insert`, `remove`, `clearRetainingCapacity`, and `clearAndFree`.
  - `ReadSingleton(T)` / `WriteSingleton(T)` (and `ReadSingletonField(.tag, T)` / `WriteSingletonField(.tag, T)`): wrap `*const Singleton(T)` / `*Singleton(T)` exposing `get() *const T` (plus `getMut() *T` and `set(T)` on `WriteSingleton`).
  - `Query(AccessTuple)` / `QueryExclude(AccessTuple, ExcludeTypes)`: wrap entity iteration over included `Read(C)`/`Write(C)` stores while enforcing per-slot `*C` vs `*const C` pointers.
  - `Group(.group_tag, .{ .pos = Write(Position), .vel = Read(Velocity) })`: concrete standalone view over a `FullOwning` group returning aligned dense slices (`[]Position`, `[]const Velocity`, `[]const EntityIdType`). `Schedule` verifies at comptime that `.group_tag` exists on `World.GroupsType`, owns every listed field, and matches each `Elem` type.
  - `EventReader(T)`: wraps `*const EventQueue(T)` from `World`'s `Singleton(EventQueue(T))`.
  - `EventWriter(T)`: wraps `*EventQueue(T)` pointing to a **per-system staging buffer** owned by `Schedule` (so multiple systems emitting `EventWriter(T)` never conflict in `ConflictGraph`).
  - `*Commands(SubsetStores)`: points to a per-system `Commands(SubsetStores)` owned by `Schedule` and bound to `world.reserver()`.
  - `*World`: exclusive world access (conflicts with all stores; allows immediate structural mutation).
- **Rationale**: Every view is a concrete Zig type with zero runtime overhead beyond its pointer(s), requires no `World` import in gameplay systems (so one system works in `ServerWorld`, `ClientWorld`, and `TestWorld`), and makes Read/Write and Value-vs-Structural contracts compiler-enforced.
- **Alternatives considered**:
  - Single polymorphic `Read(T)` for both `SparseSet(T)` and `Singleton(T)`: impossible in Zig as a standalone concrete parameter type before `World` is known, because `SparseSet` and `Singleton` expose incompatible method sets (`values()` vs `get() *const T`).
  - Separate `pub const access = .{ ... }` metadata alongside `*World`: allows accidentally mutating undeclared stores (silent data race).

### D2: Comptime `ConflictGraph` (`src/schedule/conflict_graph.zig`)
- **Choice**: For a stage of `N` systems over a `World` with `M` store fields (`M = @typeInfo(Stores).@"struct".field_names.len`):
  - Represent each system's read mask and write mask as comptime `[M]bool` arrays (arbitrary store count, no 64-store cap!).
  - Validate intra-system aliasing while building each system's masks: if any single system acquires write access to store `k` AND any second access (read or write) to store `k`, emit `@compileError`.
  - Exclusive `*World` systems set all `M` write bits to `true` (and reject any additional store view parameter on the same system).
  - For every pair $0 \le i < j < N$: add directed edge $i \to j$ iff `writes[i]` overlaps `(reads[j] | writes[j])` OR `reads[i]` overlaps `writes[j]`.
  - Perform comptime transitive reduction: remove edge $i \to j$ if $j$ is already reachable from $i$ via another path of length $\ge 2$.
  - Freeze comptime arrays:
    - `in_degrees: [N]u16`
    - `roots: []const u16` (systems with `in_degrees[i] == 0`)
    - `dependents: [N][]const u16` (exact outgoing edges per system)
    - `affinities: [N]ThreadAffinity` (`.any_thread` default, `.main_thread` if declared)
- **Rationale**: Acyclic by construction ($i < j$), zero runtime graph allocation or construction, minimal atomic `fetchSub` traffic thanks to transitive reduction, and easy comptime plan inspection (`formatPlan()`).

### D3: Encapsulated Executor Boundary (`src/schedule/executor.zig`)
- **Choice**: Both runners accept the exact same comptime `Graph` and a type-erased-free comptime `dispatchFn(comptime idx: usize, env: *RunEnv) anyerror!void`:
  1. **`SingleThreadRunner`**: `inline for (0..N) |i| try dispatchFn(i, env);` — literally zero threads, zero atomics, zero `std.Io` imports required when only `runSingleThreaded` is called (Zig lazy compilation ensures WASM/single-threaded builds never compile `TaskDagRunner` unless called!).
  2. **`TaskDagRunner`** (3B Comptime Task DAG on Zig 0.17 `std.Io`):
     - Stack state per stage execution:
       - `remaining_deps: [N]std.atomic.Value(u16)` initialized from `Graph.in_degrees`
       - `remaining_tasks: std.atomic.Value(u16) = .init(N)`
       - `first_err: ?anyerror = null` guarded by `err_mutex: std.Io.Mutex` + `has_err: std.atomic.Value(bool)`
       - `main_queue`: tiny fixed stack ring/bitset (`[N]u16` + mutex/event or atomic bitmask + `std.Io.Event`) for `.main_thread` tasks whose dependencies reached 0
       - `io_group: std.Io.Group = .init`
     - **Dispatch & continuation flow**:
       - Caller seeds all `Graph.roots`: `.main_thread` roots go into `main_queue`; `.any_thread` roots are spawned via `io_group.async(io, workerEntry, .{ state, root_idx })` (except if there are no `.main_thread` tasks and multiple roots, the caller can also help).
       - Each worker executes `task_idx` (skipping if `has_err` is already set, still decrementing dependents/remaining so the DAG drains cleanly!), then decrements `remaining_deps[dep]` for each `dep` in `Graph.dependents[task_idx]`:
         - If a `dep` hits `0` and is `.main_thread`, push to `main_queue` and signal `wake_event`.
         - If a `dep` hits `0` and is `.any_thread`, keep the **first** such `dep` as an inline continuation loop on the current worker (hot cache, zero pool round-trip!) and spawn any additional unlocked `dep`s via `io_group.async`.
       - When `remaining_tasks.fetchSub(1, .acq_rel) == 1`, signal `wake_event`.
       - Meanwhile, the calling thread loops: drain and run any ready `.main_thread` tasks inline; if `remaining_tasks.load(.acquire) == 0`, break; otherwise wait on `wake_event`.
       - Finally, call `io_group.await(io)` (guaranteeing every spawned worker has completely exited before stack `state` unwinds!), then return `first_err` if non-null.
     - **Single-system or all-main-thread stage fast path**: If `N == 0`, return immediately; if `N == 1` or every task in the stage is `.main_thread`, execute inline on the calling thread with zero `io_group` overhead!
- **Rationale**: Completely encapsulates 3B DAG complexity inside `executor.zig`; zero per-tick heap allocations; native Zig 0.17 `std.Io` integration; guarantees `.main_thread` affinity; guarantees no dangling stack state on error.
- **Alternatives considered**:
  - 3A Waves runner: simpler (~40 lines) but stalls behind stragglers and independent chains; user explicitly chose encapsulated 3B Task DAG.
  - Custom OS thread pool inside `zecs`: duplicates Zig 0.17 `std.Io.Threaded` and fights caller-owned concurrency.

### D4: Per-Stage Sync Points & Deterministic Merging (`src/schedule/schedule.zig`)
- **Choice**: `Schedule(World, RunCtx, Stages)` stores:
  - One instance of each system struct (zero-sized for stateless systems; `init`/`deinit` invoked when declared)
  - One `Commands(SubsetStores)` per system that requests `*Commands(SubsetStores)`
  - One `EventQueue(T)` staging buffer per system that requests `EventWriter(T)`
- Execution of each stage:
  1. Bind `world.reserver()` to each command-emitting system in the stage.
  2. Run the stage via `SingleThreadRunner` or `TaskDagRunner`.
  3. On success, run the stage Sync Point (single-threaded on caller thread):
     - Call `world.commitReservations()`.
     - In strict declaration order `0..N`: flush each system's `Commands` via `world.flushCommands(&cmds)` (reusing capacity; packing `FullOwning` groups incrementally in O(K)).
     - In strict declaration order `0..N`: append each system's `EventWriter(T)` staging buffer into `World`'s `Singleton(EventQueue(T))` and `clearRetainingCapacity()`.
  4. On error: clear any partial per-system staging buffers (`clearRetainingCapacity()`), commit any already-reserved entity IDs so `World` stays consistent (or roll back cleanly), and return the error without applying partial commands.

## Risks / Trade-offs

- **[Risk] `io_group.async` called from a worker thread concurrently with `io_group.await`** → **Mitigation**: The calling thread ONLY invokes `io_group.await(io)` *after* `remaining_tasks` has reached `0` (meaning every task has finished and no further `io_group.async` calls can occur!). This eliminates any race between `async` and `await` on `std.Io.Group`.
- **[Risk] `EventWriter(T)` staging buffer growth if a system forgets to clear the target `EventQueue(T)` across frames** → **Mitigation**: Staging buffers are always cleared at the sync point after merging into `World`'s `EventQueue(T)`; clearing `World`'s `EventQueue(T)` itself stays explicit (e.g. a dedicated end-of-stage/end-of-tick clear system or platform driver call) so fixed-step edge semantics are never broken behind the user's back.
- **[Risk] Error during a multi-threaded stage after some systems already reserved entity IDs via `world.reserver()`** → **Mitigation**: On error, after all workers drain, call `world.commitReservations()` (so `generations` stays consistent with `next_entity`) and discard uncommitted command/event buffers via `clearRetainingCapacity()`, preventing inconsistent entity table state.
- **[Risk] Compile-time cost on very large stages** → **Mitigation**: Keep `ConflictGraph` store masks as flat fixed `[M]bool` arrays evaluated once per stage type at comptime; avoid O(N³) blowup by using simple reachability only for stages where `N > 1` (typical game stage is 5–40 systems, sub-millisecond at comptime).
