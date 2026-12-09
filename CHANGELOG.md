# Changelog

All notable changes to this project are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning follows [SemVer](https://semver.org/). Starting with `1.0.0`,
breaking changes to the public `ecs` module require a major version bump.
Pin consumers to a release tag.

## [Unreleased]

## [1.2.0] — 2026-12-10

### Added

- Capacity-retaining `SparseSet(T).copyFrom(allocator, src)` preserving exact dense ordering (`entities()` and `values()`), supporting zero-sized components and self-copy no-op, reusing warm capacity and sparse pages with zero allocations, maintaining strong OOM atomicity, and tracking debug `structural_version` (`BL-06`).
- Dense-only `World.Snapshot(options)` (`src/snapshot.zig`, `ecs.SnapshotRestoreError`) for deterministic rollback rings, undo/redo, and checkpoints: captures the entity registry (`next_entity`, `generations`, exact `recycled` LIFO stack), all `.entity_store` fields by default (zero sparse pages, zero-alloc steady-state `@memcpy`), and `FullOwning` group sizes; excludes `.singleton` fields by default with opt-in `.singletons` (comptime recursive `deinit` rejection) and optional `.exclude_stores` (clear-on-restore with comptime `FullOwning` group-split rejection); enforces `error.EmptySnapshot`, `!reservations_active`, and strong OOM atomicity (`BL-06`).
- Sanctioned Save/Load entity registry boundary on `World`: read-only `world.entityRegistry()` returning `ecs.EntityRegistryView`, and validated `world.loadEntityRegistry(generations, recycled)` (`ecs.LoadEntityRegistryError`) supporting both explicit LIFO `recycled` slices and `null` deterministic reverse-order reconstruction while clearing entity stores and resetting `FullOwning` groups atomically (`BL-06`).

## [1.1.0] — 2026-12-09

### Added

- Standalone `ecs.join(.{ ... })`, `ecs.joinExclude(.{ ... }, .{ ... })`, and `ecs.JoinIterator` multi-store iterators over `Read`/`Write`/`ReadField`/`WriteField` and `*SparseSet`/`*const SparseSet` with dynamic smallest-driver selection, direct dense indexing on the driver store, and ZST support (`BL-07`).
- `World.groupSize(.group)` for `*const World` read-only `FullOwning` group size inspection (with runtime-safe drift checks) and `World.destroyAllInStore(.field)` for zero-temp-allocation, OOM-safe, ABA-safe selective entity destruction (`BL-16`).
- Multi-component bundle spawning via `World.spawn(.{ ... })` (with strong OOM rollback across both fresh and recycled entity slots) and additive `Commands.addBundle(ref, .{ ... })` / `Commands.spawnWithBundle(.{ ... })` with upfront OOM atomicity (`BL-17`).

### Fixed

- `Singleton(T).init(allocator)` now verifies `param_types[0] == std.mem.Allocator` (and guards `init`/`deinit` reflection with `@typeInfo(...) == .@"fn"` and `param_types[1] == std.mem.Allocator`), allowing default-initializable singletons that declare non-allocator convenience constructors (e.g. `pub fn init(seed: u64)`) to initialize cleanly via their default field values (`BL-15`).

## [1.0.0] — 2026-12-07

First stable release of `zecs` for **Zig 0.17.0**.

### Added

- `World.clearEntities()` for OOM-safe, capacity-retaining bulk entity and `FullOwning` group resets that transition live generations from even to odd (preventing ABA aliasing of stale `EntityRef`s) while leaving `Singleton` stores intact.
- `World.clearEventQueues()` (via `EventQueue.is_event_queue`) to clear every `Singleton(EventQueue(T))` retaining capacity without affecting non-event singletons or entity stores.
- Comptime-strippable, runtime-level-controlled debug logging (`ecs.log`, `LogLevel`, `LogCategory`, `LogCategorySet`) with `enable_logging` and `log_level` build options, lock-free runtime level/category filtering, `std.log.scoped(.zecs)` emission, and optional `setSink(...)` callback (compiles to zero bytes in release modes by default).
- Gameplay-shaped example `examples/combat.zig` showcasing `ecs.Entities` target dereferencing, subset-typed deferred `Commands` (`spawn` + `destroy`), `EventQueue` stage handoff, ABA-safe generation recycling, and `World.clearEntities()`.
- Multi-mode GitHub Actions CI matrix verifying `zig fmt --check .`, unit tests, and examples across `Debug`, `ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`, and `enable_logging` build option overrides.

### Changed

- Removed `comptimePrint` tuple indexing in `Schedule`/`access` and duplicate `analyzeSystem` passes in `ConflictGraph`, adding scaled internal `@setEvalBranchQuota` budgets so realistic multi-stage schedules (6+ stages, 16+ stores, 12+ systems) compile without caller quota workarounds.
- Documented arrival-order ID semantics for concurrent `Commands.spawn()` across parallel systems under `runMultiThreaded` while preserving deterministic declaration-order command flushes and event merges.
- Stabilized the `ecs` module public API under SemVer `1.0.0`.

### Removed

- Internal-shaped root re-exports `isAlive`, `getComponent` (which exposed `*const std.ArrayList(GenerationType)`), and `GroupState` from `src/root.zig`; use `world.isAlive`, `world.getComponent`, `ecs.Entities`, `ecs.FullOwning`, `world.groupView`, and `ecs.Group` instead.

## [0.3.0] — 2026-12-06

### Added

- Unmanaged paged `SparseSet(T)` with lazy sparse pages, zero-byte ZST tag support, strong OOM atomicity, and debug-only `structuralVersion()` tracking.
- Value-carrying `Singleton(T)` with comptime-resolved `init`/`deinit` and explicit `StoreKind` (`entity_store` / `singleton`).
- Single pure-data, unpinned `World(Config)` with hook-free comptime `FullOwning` groups, `world.syncGroups()`, field-tag component helpers (`addComponent`/`removeComponent`/`getComponent`), `world.ref(id)`, and `MergeStructs`.
- Even/odd generational entity liveness (`even` = alive, `odd` = dead/recycled) across `World`, `EntityReserver`, and `entity/constants.zig`, ensuring uncommitted fresh and recycled reservations consistently report `isAlive == false` until `commitReservations()`.
- Subset-typed deferred `Commands(SubsetStores)`, generic multi-reader `EventQueue(T)`, and `FixedClock`.
- Comptime `ConflictGraph`, multi-stage `Schedule(World, RunCtx, Stages)` with deterministic sync points, single-threaded (`runSingleThreaded`) and Zig 0.17 `std.Io` multi-threaded (`runMultiThreaded`) Task DAG runners, `.main_thread` affinity, and compiler-enforced views (`Read`/`Write`, `ReadSingleton`/`WriteSingleton`, `*Field` variants, `Entities`, `Group`, `EventReader`, `EventWriter`).

### Changed

- Updated `examples/movers.zig` and `examples/render_observer.zig` to the pure-data `World` and `Schedule` architecture (including ST/MT schedule parity and a strictly read-only `*const World` render schedule).
- Removed stale `CONTEXT.md` entry from `build.zig.zon` package paths.

### Removed

- Legacy storage/world wrappers (`DenseSparseSet`, `RingBufferedSparseSet`, `DoubleBufferedSparseSet`, `ComponentStore`, `SingletonStore`, `WorldWithGroups`, `WorldWithRender`, `WorldWithGroupsAndRender`, `GroupHook`, `CommandQueues`, `InputState`).
- Standalone `query`/`queryExclude`/`makeQueries` and `Schedule` `Query`/`QueryExclude` views (replaced by direct `Read`/`Write` slice iteration and `Group` views).
- Retired pre-`Schedule` wrappers (`ThrottledSystem`, `ThrottledSystemN`, `Metrics`, `render_system.zig`).

## [0.2.0] — 2026-12-05

### Added

- `WorldWithRender`, `WorldWithGroupsAndRender`, and `Empty` for declaring comptime render systems walked by `world.render(frame, alpha)`.
- `examples/render_observer.zig` demonstrating render systems and `RingBufferedSparseSet` interpolation (`previousSlice` / `currentSlice`) with platform resources kept outside `World`.

### Changed

- Updated toolchain requirement to **Zig 0.17.0** (migrated `@typeInfo` struct reflection to SoA `field_names`/`field_types`, replaced `**` with `@splat`, `std.meta.Tuple` with `@Tuple`, and cleaned up Zig 0.17 deprecations including `std.ArrayList`, `std.heap.SafeAllocator`, `builtin.mode == .debug`, and `builtin.mode.runtimeSafety()`).
- `makeQueries` now takes `comptime Stores: type` instead of `[]const std.builtin.Type.StructField` (removed in Zig 0.17.0).
- Source files are grouped by role (`entity/`, `store/`, `group/`, `query/`,
  `command/`, `input/`, `system/`). Exports from the `ecs` module are unchanged.

## [0.1.3] — 2026-09-02

### Changed

- Full-owning groups are addressed by Groups field name: `world.groupView(.movers)`
  matches `world.clearGroup(.movers)`.
- `FullOwningGroup(Stores, Groups, .movers)` — the owned field set is written
  only on `FullOwning`.
- Iteration is `groupSlice()` (one size read; packed prefixes + entity ids).
  `slice` / `entities` / `entitiesOf` and `World.GroupView` are removed.
- `GroupRuntime`, `validateGroups`, `validateGroupsMessage`, `findGroupIndex`,
  and `SparseSetGroupSorter` are no longer re-exported from the `ecs` module.

## [0.1.2] — 2026-09-02

### Changed

- `World.init` is in-place (`fn init(self: *Self, allocator) void`). It
  constructs stores, wires group hooks, and binds systems in one call.
  `initSystems` is removed. Do not copy World after `init`.

## [0.1.1] — 2026-09-01

### Changed

- `World.init` takes only an allocator. World never performed I/O; Debug
  metrics in `ThrottledSystem` timestamp via an internal clock.
- Comments no longer cite IdleGenerator ADRs (`ADR-0001` / `0002` / `0003`)
  that are not in this repository.

### Fixed

- `DoubleBufferedSparseSet.advance` so `World.advanceRingBuffers` actually
  rotates ping-pong stores (only `swap()` existed before).
- `RingBufferedSparseSet.getConst` for parity with `SparseSet` /
  `DenseSparseSet`.

## [0.1.0] — 2026-09-01

Initial extract of the raw ECS from
[IdleGenerator](https://github.com/stayler92/IdleGenerator) (`f35aa86`).

### Added

- `World(Stores, Systems)` and `WorldWithGroups(Stores, Systems, Groups)`
- Generational `EntityRef` (`createEntity` / `destroyEntity` / `isAlive`)
- Store backends: `SparseSet`, `DenseSparseSet`, `RingBufferedSparseSet`,
  `DoubleBufferedSparseSet`, `SingletonStore`, `SlidingWindow`
- EnTT-style full-owning groups (`FullOwning`, `groupView`, `clearGroup`)
- `ComponentStore(T)` vtable + adapters
- `query` / `queryExclude`
- Engine companions: `CommandQueues`, `InputState`, `ThrottledSystem`
- Unit tests pulled in via `src/root.zig`
- `examples/movers.zig`

### Extract deltas vs IdleGenerator `src/ecs/`

- `scene.zig` excluded (renderer-coupled; see 0.2 roadmap)
- `std.debug.print` stripped from `world.zig` tests (Zig 0.16 test runner treats stderr as failure)
- `SparseSetGroupSorter.sort` now calls `SparseSet.swapDense` (the old copy assigned `usize` into a `u32` sparse index and did not compile once exported)

### Not in 0.1.0

- `Scene` / `Platform` — engine-shaped, but IdleGenerator's copy depends on
  an ANSI renderer. Planned for 0.2; see [docs/roadmap.md](docs/roadmap.md).
- Renderer, game systems, templates, HUD.

[1.1.0]: https://github.com/stayler92/zecs/releases/tag/1.1.0
[1.0.0]: https://github.com/stayler92/zecs/releases/tag/1.0.0
[0.3.0]: https://github.com/stayler92/zecs/releases/tag/0.3.0
[0.2.0]: https://github.com/stayler92/zecs/releases/tag/0.2.0
[0.1.3]: https://github.com/stayler92/zecs/releases/tag/0.1.3
[0.1.2]: https://github.com/stayler92/zecs/releases/tag/0.1.2
[0.1.1]: https://github.com/stayler92/zecs/releases/tag/0.1.1
[0.1.0]: https://github.com/stayler92/zecs/releases/tag/0.1.0
