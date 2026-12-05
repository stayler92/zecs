# Proposal

## Why

The current component storage layer in `zecs` splits per-entity storage across four overlapping types (`SparseSet`, `DenseSparseSet`, `RingBufferedSparseSet`, `DoubleBufferedSparseSet`) plus a runtime-erased `ComponentStore` vtable and a UI-flavored `SingletonStore`. This fragmentation creates real safety and performance defects: HashMap-backed random access in `SparseSet`, release-mode UB and `O(max_entity_id)` memory bloat in `DenseSparseSet`, mutable `[]EntityIdType` slices that allow silent invariant corruption, unused `mutation_count` tracking, vtable overhead on hot `get(id)` paths, and fragile `@hasDecl(FType, "remove")` duck-typing in `World`.

Unifying the storage backbone around an unmanaged, paged `SparseSet(T)` and a value-carrying `Singleton(T)` establishes a memory-safe, cache-local, strongly typed, Zig-idiomatic foundation that is easy to test and reason about in real projects while keeping the store contract open for future specialized stores.

## What Changes

- **BREAKING**: Replace the HashMap-backed `SparseSet(T)` with an unmanaged, paged `SparseSet(T)` (`SparseSet(T).empty`, explicit `allocator` on allocating methods) providing O(1) non-hashing random access, lazy sparse-page allocation, SoA dense iteration, zero-byte payload storage for zero-sized types (`@sizeOf(T) == 0`), always-const `entities()`, strong OOM atomicity, debug-only structural version tracking, and optional runtime `?GroupHook` support for `FullOwning` groups.
- **BREAKING**: Replace `SingletonStore(T)` (which forced `?T` and `select`/`deselect` naming) with `Singleton(T)`, storing `T` directly (with `Singleton(?T)` for optional singletons), comptime init/deinit support, and const-correct `get()` / `getMut()` / `set()` access.
- **BREAKING**: Introduce explicit comptime store identity (`store_kind`: `.entity_store` / `.singleton`) so `World` sweeps entity components by declared store kind instead of duck-typing `@hasDecl(FType, "remove")`.
- **BREAKING**: Remove `DenseSparseSet`, `DoubleBufferedSparseSet`, `RingBufferedSparseSet`, and the `ComponentStore(T)` runtime vtable (and its adapters). Systems bind directly to concrete `*SparseSet(T)` / `*const SparseSet(T)` and `*Singleton(T)` / `*const Singleton(T)` pointers.
- **BREAKING**: Remove `tickPressurePass` and `World.runMemoryPressurePass`; pre-allocation becomes an explicit `ensureTotalCapacity(allocator, n)` call.
- **BREAKING**: Update `World.addComponent` and `World.removeComponent` to require `EntityRef` and enforce `isAlive(ref)` consistently with `World.getComponent` and `World.destroyEntity`.
- Move `SlidingWindow` out of `src/store/` to `src/shared/` since it is a general-purpose utility rather than an ECS component store.
- Align existing consumers (`src/world.zig`, `src/query/query.zig`, `src/group/group.zig`, `src/store/sparse_set_sort.zig`, `src/entity/constants.zig`, `src/root.zig`, and `examples/`) to the new storage API, including fixing `FullOwningGroup.groupSlice().entities` to `[]const EntityIdType` and wiring `query`/`queryExclude` to assert debug structural version stability during iteration.

## Capabilities

### New Capabilities
- `component-storage`: Defines the core ECS storage primitives (`SparseSet(T)` and `Singleton(T)`), their memory layout and safety invariants, unmanaged allocator semantics, zero-sized tag handling, group-hook contract, explicit comptime store identity, and `World`/system access boundaries.

### Modified Capabilities
<!-- No existing specs exist under openspec/specs/. -->

## Impact

- **Removed files**: `src/store/dense_sparse_set.zig`, `src/store/double_buffer_sparse_set.zig`, `src/store/ring_buffered_sparse_set.zig`, `src/store/component_store.zig`.
- **Moved files**: `src/store/sliding_window.zig` -> `src/shared/sliding_window.zig`.
- **Rewritten / renamed files**: `src/store/sparse_set.zig`, `src/store/singleton_store.zig` (or `src/store/singleton.zig`), `src/store/sparse_set_sort.zig`.
- **Updated consumers**: `src/root.zig`, `src/world.zig`, `src/query/query.zig`, `src/group/group.zig`, `src/entity/constants.zig`, `examples/movers.zig`, `examples/render_observer.zig`.
- **Out of scope**: Re-introducing buffered/history stores (`BufferedSparseSet`), redesigning `query` to accept standalone store pointers instead of `&world.stores`, or redesigning `FullOwningGroup` ergonomics beyond aligning with the updated `SparseSet(T)` contract.
