# Proposal

## Why

`World` currently bundles entity storage, simulation systems, render systems, and self-referential runtime hooks into four combinatorial wrapper types (`World`, `WorldWithGroups`, `WorldWithRender`, `WorldWithGroupsAndRender`). That coupling prevents sharing one world definition across single-threaded, multi-threaded, desktop, WASM, and headless-server targets, hides cross-store mutations inside `SparseSet` group hooks, and bakes platform-specific schemas (`InputState`, duck-typed `clearTickScoped`/`advanceRingBuffers`) into the core.

Separating pure columnar state and generic event/timing primitives from execution scheduling is the foundation for safe single- and multi-threaded orchestration (delivered in the follow-up `schedule-execution` change).

## What Changes

- **BREAKING**: Replace `World`, `WorldWithGroups`, `WorldWithRender`, and `WorldWithGroupsAndRender` with a single pure-data `World(Config)` type (`Config` specifying `.stores` and optional `.groups`, defaulting to `Empty`). Remove `systems`, `render_systems`, `tick()`, `render()`, `advanceRingBuffers()`, and duck-typed `clearTickScoped()` sweeps from `World`.
- **BREAKING**: Enforce uniform `Stores` containing only `SparseSet(T)` and `Singleton(T)` (validated at comptime via `store_kind`); remove ad-hoc duck-typed store initialization/cleanup paths.
- **BREAKING**: Remove `?GroupHook`, `GroupHook`, and `clearRetainingCapacityUnchecked` from `SparseSet(T)`. Maintain `FullOwning` groups incrementally in O(1) via comptime-dispatched `World` structural operations (`addComponent`, `removeComponent`, `destroyEntity`, `clearGroup`, `flushCommands`), eliminating all self-referential pointers so `World` is unpinned and value-initialized (`var world = MyWorld.init(allocator)`). Add debug/safe-mode group drift detection via `structuralVersion()` and an explicit `syncGroups()` escape hatch for bulk raw loading.
- **BREAKING**: Change `World.addComponent`, `World.removeComponent`, and `World.getComponent` to address stores by comptime field tag (e.g. `.pos`) instead of raw store pointers so `World` knows group ownership at comptime.
- Add lock-free atomic entity ID reservation on `World` (`reserveEntity` / `commitReservations`) so parallel deferred commands can obtain real `EntityRef` handles immediately (reusing recycled IDs lock-free where available).
- Add subset-typed deferred structural `Commands(SubsetStores)` backed by a compact flat op log and aligned byte payload arena, with comptime validation and O(K) deterministic flushing into any superset `World` via `world.flushCommands(&cmds)`.
- Add generic multi-reader `EventQueue(T)` (usable inside `Singleton(EventQueue(T))`) and pure-logic `FixedClock` (fixed-step accumulator, debt clamp, step drain, interpolation `alpha`).
- Add `MergeStructs` comptime helper for explicit Zig composition of store and group structs across targets (e.g. `SimStores` + `RenderStores`).
- **BREAKING**: Remove legacy `CommandQueues` and hardcoded desktop `InputState` (`Key`, `MouseButton`, `Vec2`) from `zecs` core exports (concrete device/platform schemas belong in games, examples, or platform adapters).
- Update `examples/movers.zig` and `examples/render_observer.zig` to use pure-data `World(Config)` directly until `schedule-execution` introduces `Schedule`.

## Capabilities

### New Capabilities

- `world-data-model`: Pure-data `World(Config)` with uniform `SparseSet`/`Singleton` stores, unpinned value initialization, comptime hook-free `FullOwning` groups, atomic entity ID reservation, subset-typed deferred `Commands(SubsetStores)`, and `MergeStructs` composition.
- `event-and-clock`: Platform-agnostic generic `EventQueue(T)` multi-reader event container and `FixedClock` fixed-timestep accumulator with debt clamping and interpolation `alpha`.

### Modified Capabilities

<!-- No archived specs exist under openspec/specs/ yet. Note: removing GroupHook and clearRetainingCapacityUnchecked from SparseSet(T) supersedes the GroupHook requirement in the pending unarchived `component-storage` change. -->

## Impact

- **Core files modified**: `src/world.zig`, `src/group/group.zig`, `src/store/sparse_set.zig`, `src/entity/constants.zig`, `src/root.zig`.
- **New modules**: `src/command/commands.zig`, `src/event/event_queue.zig`, `src/time/fixed_clock.zig`, `src/shared/merge_structs.zig`.
- **Removed/retired modules**: `src/command/command_queues.zig`, `src/input/input_state.zig` (device schemas move to user/example code).
- **Updated examples**: `examples/movers.zig`, `examples/render_observer.zig`.
- **Downstream change**: Directly enables the follow-up `schedule-execution` change (`Read`/`Write`/`Query`/`Group`/`EventReader`/`EventWriter` views, comptime `ConflictGraph`, `Schedule`, `SingleThreadRunner`, and `TaskDagRunner`).
- **Pending spec coordination**: Supersedes `SparseSet` `GroupHook` and `clearRetainingCapacityUnchecked` from the unarchived `component-storage` change.
