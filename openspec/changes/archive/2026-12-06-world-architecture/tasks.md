# Tasks

## 1. Schema Composition, Events, and Fixed-Timestep Clock

- [x] 1.1 Create `src/shared/merge_structs.zig` implementing `MergeStructs` using Zig 0.17 SoA `@typeInfo`/`@Struct` with duplicate-field compile-time rejection, and verify unit tests pass for disjoint merges, default-value preservation, and empty structs.
- [x] 1.2 Create `src/event/event_queue.zig` implementing unmanaged `EventQueue(T)` (`.empty`, `push`, `appendSlice`, `items`, `len`, `isEmpty`, `clearRetainingCapacity`, `clearAndFree`, `deinit`) compatible with `Singleton(EventQueue(T))`, and verify unit tests cover multi-reader non-destructive reads, capacity retention, and zero leaks.
- [x] 1.3 Create `src/time/fixed_clock.zig` implementing `FixedClock` (`init`, `accumulate`, `step`, `alpha`, debt clamping, dropped-time tracking, non-positive `dt` guard), and verify unit tests cover 0-step, multi-step, clamped-debt, remainder-carry, and negative-`dt` scenarios.

## 2. Hook-Free SparseSet and Comptime Group Engine

- [x] 2.1 Remove `GroupHook`, `group_hook`, and `clearRetainingCapacityUnchecked` from `src/store/sparse_set.zig`, simplifying `clearRetainingCapacity` and `clearAndFree`, and update `sparse_set.zig` unit tests to confirm `@sizeOf` shrinkage and clean `clearRetainingCapacity`/`clearAndFree`/`swapDense` behavior.
- [x] 2.2 Refactor `src/group/group.zig` to remove `GroupRuntime.wireHooks` and runtime function-pointer callbacks, providing pure stateless comptime helpers for group membership lookup, O(1) incremental `packEntity`/`unpackEntity`, `clearGroup`, linear `syncGroup`, and runtime-safe `structuralVersion` drift helpers; verify all `group.zig` unit tests pass.

## 3. Pure-Data World and Atomic Entity Reservation

- [x] 3.1 Create `src/entity/reserver.zig` (or embed in `src/entity/`) implementing `EntityReserver` (atomic `recycled_cursor` CAS pop + atomic `next_entity` increment + `commitReservations`) and verify single-threaded and concurrent multi-threaded unit tests produce unique `EntityRef`s, reuse recycled IDs, and detect `error.TooManyEntities`.
- [x] 3.2 Rewrite `src/world.zig` to expose a single pure-data `World(Config)` (`WorldConfig = .{ .stores, .groups = Empty }`) with uniform `store_kind` validation, unpinned value-return `init(allocator)`, field-tag `addComponent`/`removeComponent`/`getComponent`, hook-free comptime `FullOwning` maintenance, `clearGroup`, `syncGroups`, safe-mode drift assertions on `groupView`, and `reserver()`/`commitReservations()`; verify unit tests cover value-move safety, uniform stores, groups, drift detection, and liveness checks.

## 4. Subset-Typed Deferred Commands

- [x] 4.1 Create `src/command/commands.zig` implementing `Commands(SubsetStores)` backed by flat `ops` and aligned `payload` byte buffers (including ZST components, `Commands(Empty)`, `spawn`, `destroy`, `add`, `remove`, `clearRetainingCapacity`, `deinit`) and wire `World.flushCommands(&cmds)` with comptime subset validation and emission-order replay; verify unit tests cover `SimStores` flushing into superset `ClientWorld`, `Commands(Empty)`, ZST payloads, stale targets, order preservation, group packing on flush, and zero leaks.

## 5. Exports, Cleanup, Examples, and Integration Verification

- [x] 5.1 Remove legacy `src/command/command_queues.zig` and `src/input/input_state.zig`, remove `WorldWith*`, `GroupHook`, `CommandQueues`, and `InputState` from `src/root.zig`, and export `World`, `WorldConfig`, `Empty`, `MergeStructs`, `Commands`, `EntityReserver`, `EventQueue`, and `FixedClock`; verify `zig build test` compiles cleanly with updated `ThrottledSystem` tests decoupled from the old `World.tick`.
- [x] 5.2 Update `examples/movers.zig` and `examples/render_observer.zig` to use pure-data `World(Config)`, field-tag component helpers, `FixedClock`, and `EventQueue` (with `render_observer.zig` defining its own local frame/input types), and verify `zig build example` runs both examples with expected output.
- [x] 5.3 Run full verification across build modes (`zig fmt --check .`, `zig build test --summary all`, `zig build test -Doptimize=ReleaseSafe --summary all`, `zig build test -Doptimize=ReleaseFast --summary all`, `zig build example`) and verify all tests and examples pass with zero warnings or leaks.
