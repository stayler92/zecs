# Changelog

All notable changes to this project are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Versioning follows [SemVer](https://semver.org/). **0.x is unstable**: the
public API may change without a major bump. Pin consumers to a tag.

## [Unreleased]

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

[0.3.0]: https://github.com/stayler92/zecs/releases/tag/0.3.0
[0.2.0]: https://github.com/stayler92/zecs/releases/tag/0.2.0
[0.1.3]: https://github.com/stayler92/zecs/releases/tag/0.1.3
[0.1.2]: https://github.com/stayler92/zecs/releases/tag/0.1.2
[0.1.1]: https://github.com/stayler92/zecs/releases/tag/0.1.1
[0.1.0]: https://github.com/stayler92/zecs/releases/tag/0.1.0
