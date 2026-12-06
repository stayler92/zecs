# Tasks

## 1. Compiler-Enforced System Access Views

- [x] 1.1 Create `src/schedule/access.zig` implementing concrete `Read(T)`, `Write(T)`, `ReadField`, `WriteField`, `ReadSingleton(T)`, `WriteSingleton(T)`, `ReadSingletonField`, `WriteSingletonField`, `EventReader(T)`, `EventWriter(T)`, and `ThreadAffinity`, ensuring `Write(T)` omits structural `SparseSet` methods; verify unit tests cover value mutation, constness, field-tag disambiguation, and event reading/writing.
- [x] 1.2 Add `Query(AccessTuple)`, `QueryExclude(AccessTuple, ExcludeTypes)`, and `Group(group_tag, access_spec)` concrete views to `src/schedule/access.zig` with per-slot/per-field `Read`/`Write` constness and comptime store/group resolution helpers; verify unit tests cover mixed `Read`/`Write` iteration, exclusions, and aligned `Group` slices with `[]const EntityIdType`.

## 2. Comptime Conflict Graph Analyzer

- [x] 2.1 Create `src/schedule/conflict_graph.zig` implementing comptime parameter reflection over `System.run` (stateless, stateful `self: *@This()`, optional `RunCtx`, `*Commands(SubsetStores)`, `*World`, access views, and `thread_affinity`), intra-system aliasing detection, group expansion, declaration-order edge construction, transitive edge reduction, and comptime plan inspection; verify unit tests assert exact `roots`, `in_degrees`, `dependents`, transitive pruning, group expansion, exclusive barriers, and aliasing/missing-store diagnostics.

## 3. Encapsulated Execution Backends

- [x] 3.1 Create `src/schedule/executor.zig` implementing `SingleThreadRunner` (zero-thread, zero-atomic inline loop) and encapsulated `TaskDagRunner` (3B stack-allocated atomic countdown DAG built on Zig 0.17 `std.Io.Group`, continuation chaining, `.main_thread` affinity loop on caller thread, single-task/all-main fast path, and safe first-error drain); verify unit tests exercise single-threaded execution, multi-threaded independent chains on `std.Io.Threaded`, `.main_thread` thread-ID pinning, and error propagation without leaks or races.

## 4. Multi-Stage Schedule and Sync Points

- [x] 4.1 Create `src/schedule/schedule.zig` implementing `stage(name, systems)` and `Schedule(World, RunCtx, Stages)` with stateful system `init`/`deinit`, per-system `Commands(SubsetStores)` and `EventWriter(T)` staging buffers, `runSingleThreaded(&world, ctx)`, `runMultiThreaded(&world, ctx, io)`, and deterministic declaration-order inter-stage sync points (reservation commit, command flush, group packing, event merge, error cleanup); verify unit tests confirm identical results across single-threaded and multi-threaded runs, cross-stage spawning into `FullOwning` groups, parallel `EventWriter` ordering, and zero leaks.

## 5. Exports, Examples, and End-to-End Verification

- [x] 5.1 Export `Schedule`, `stage`, `Read`, `Write`, `ReadField`, `WriteField`, `ReadSingleton`, `WriteSingleton`, `ReadSingletonField`, `WriteSingletonField`, `Query`, `QueryExclude`, `Group`, `EventReader`, `EventWriter`, `ThreadAffinity`, and `ConflictGraph` from `src/root.zig`; verify `zig build test` discovers and runs all schedule tests.
- [x] 5.2 Upgrade `examples/movers.zig` and `examples/render_observer.zig` to use `Schedule` + `FixedClock` + `EventQueue` (demonstrating separate `FixedSim` and read-only `Render` schedules with `RunCtx` and both `runSingleThreaded` and `runMultiThreaded`), and verify `zig build example` runs both examples with expected output.
- [x] 5.3 Run full verification across build modes (`zig fmt --check .`, `zig build test --summary all`, `zig build test -Doptimize=ReleaseSafe --summary all`, `zig build test -Doptimize=ReleaseFast --summary all`, `zig build example`) and verify all tests and examples pass with zero warnings or leaks.
