# Tasks

## 1. Core Storage Primitives

- [x] 1.1 Define `StoreKind` (`enum { entity_store, singleton }`) in `src/store/store_kind.zig` (or export from `src/store/sparse_set.zig`) and verify it compiles cleanly as a shared store identity type.
- [x] 1.2 Rewrite `src/store/sparse_set.zig` as an unmanaged, paged `SparseSet(T)` (`empty`, `deinit(allocator)`, `insert(allocator, id, value)`, `remove(id)`, `contains(id)`, `get(id)`, `getMut(id)`, `indexOf(id)`, `count()`, `entities()`, `values()`, `valuesMut()`, `clearRetainingCapacity()`, `clearRetainingCapacityUnchecked()`, `clearAndFree(allocator)`, `ensureTotalCapacity(allocator, capacity)`, `swapDense(i, j)`, `GroupHook`, `store_kind = .entity_store`, `Elem = T`, debug-only `structural_version`, ZST zero-payload storage, and `error.InvalidEntityId` sentinel guard) and verify all `SparseSet` unit tests pass — including empty zero-alloc, multi-page lazy lookup, value-only no-alloc update, OOM atomicity across page-dir/page/dense failure points, invalid sentinel rejection, swap-remove, ZST tag storage, `clearRetainingCapacity` / `clearAndFree`, `swapDense`, and `GroupHook` timing.
- [x] 1.3 Replace `src/store/singleton_store.zig` with `src/store/singleton.zig` implementing `Singleton(T)` (`store_kind = .singleton`, `Elem = T`, `init(allocator)`, `initValue(value)`, `deinit(allocator)`, `get()`, `getMut()`, `set(value)`) with comptime init/deinit resolution and verify unit tests pass for value structs, `Singleton(?T)`, unmanaged `.empty` inner types, allocator-initialized inner types, and `@sizeOf(Singleton(T)) == @sizeOf(T)`.

## 2. Retire Replaced Stores and Relocate Utilities

- [x] 2.1 Move `src/store/sliding_window.zig` to `src/shared/sliding_window.zig`, update its import in `src/root.zig`, and verify `SlidingWindow` unit tests continue to pass.
- [x] 2.2 Remove `src/store/dense_sparse_set.zig`, `src/store/double_buffer_sparse_set.zig`, `src/store/ring_buffered_sparse_set.zig`, and `src/store/component_store.zig`, and remove their exports from `src/root.zig` while exporting `Singleton` and `StoreKind`; verify no stale imports of removed files remain via codebase search.
- [x] 2.3 Update `src/store/sparse_set_sort.zig` to use `SparseSet(T)`'s unmanaged API (`indexOf`, `swapDense`, `entities()`, `get()`) and verify all `SparseSetGroupSorter` unit tests pass.

## 3. Align Entity Helpers, Groups, Queries, and World

- [x] 3.1 Update `src/entity/constants.zig` so `getComponent` accepts any concrete entity store pointer (`store: anytype`) instead of `ComponentStore(T)` and verify const/mutable lookup works with `SparseSet(T)`.
- [x] 3.2 Update `src/group/group.zig` (`isSparseSetType`, `FullOwningGroup`, `GroupRuntime`) to match `store_kind == .entity_store`, expose `groupSlice().entities` as `[]const EntityIdType`, call `entities()` / `valuesMut()` / `contains()` / `clearRetainingCapacityUnchecked()`, and verify all `group.zig` unit tests pass (including ZST tag group membership).
- [x] 3.3 Update `src/query/query.zig` to resolve component stores via `store_kind == .entity_store` and `Elem == C`, eliminate the redundant `has` + `get` double lookup per matched entity, capture and assert debug `structural_version` stability in `next()`, and verify all `query` / `queryExclude` tests pass (including debug mutation-detection coverage).
- [x] 3.4 Update `src/world.zig` to initialize/deinit unmanaged `SparseSet(T)` and `Singleton(T)` (alongside existing `CommandQueues` / `InputState` helpers), dispatch `clearEntityComponents` strictly by `store_kind == .entity_store`, remove `runMemoryPressurePass`, enforce `EntityRef` + `isAlive` on `addComponent` (returning `error.StaleEntity` on stale ref) and `removeComponent`, and update all `world.zig` unit tests (including a regression test proving a `Singleton` whose inner type defines `remove(u32)` is not called on `destroyEntity`, and a lightweight mock-store test for `advanceRingBuffers`) so all `world.zig` tests pass.

## 4. Align Examples and Full Verification

- [x] 4.1 Update `examples/movers.zig` and `examples/render_observer.zig` to use unmanaged `SparseSet(T)` and concrete `*SparseSet(T)` / `*const SparseSet(T)` pointers directly (removing `RingBufferedSparseSet` and `ComponentStore` usage) and verify `zig build example` builds and runs cleanly.
- [x] 4.2 Run `zig build test` in Debug and ReleaseSafe, plus `zig build test -Doptimize=ReleaseFast` (including a comptime test confirming zero-byte `structural_version` in non-safety builds), and verify all tests and examples pass with zero memory leaks.
