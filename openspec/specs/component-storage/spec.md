# Component Storage Specification

## Purpose

Defines the `ComponentStore(T)` fat-pointer vtable and adapters, all per-entity store backends (`SparseSet`, `DenseSparseSet`, `RingBufferedSparseSet`, `DoubleBufferedSparseSet`), global/utility containers (`SingletonStore`, `SlidingWindow`), and the internal dense-prefix sorter (`SparseSetGroupSorter`).

**Authoritative sources**: `src/store/component_store.zig`, `src/store/sparse_set.zig`, `src/store/dense_sparse_set.zig`, `src/store/ring_buffered_sparse_set.zig`, `src/store/double_buffer_sparse_set.zig`, `src/store/singleton_store.zig`, `src/store/sliding_window.zig`, `src/store/sparse_set_sort.zig`, `docs/01-data-storage.md`, `docs/appendix-store-backends.md`.

## Requirements

### Requirement: ComponentStore(T) Fat-Pointer Vtable and Adapters
`ComponentStore(comptime T: type)` SHALL provide a non-owning fat pointer `{ ptr: *anyopaque, vtable: *const VTable }` that erases the concrete store backend while keeping component type `T` known at comptime. Its `VTable` SHALL expose exactly five operations:
- `get(id: EntityIdType) ?*T`
- `denseSlice() []T`
- `entitySlice() []EntityIdType`
- `insert(id: EntityIdType, v: T) anyerror!void`
- `remove(id: EntityIdType) void` (discarding any boolean return from the underlying store)

The library SHALL export concrete adapters `sparseSetStore`, `denseSparseSetStore`, and `ringBufferedSparseSetStore`, and each corresponding store MUST expose a `.componentStore()` convenience method.

#### Scenario: Swapping backing store preserves system behavior
- **GIVEN** a `SparseSet(i32)` and a `DenseSparseSet(i32)` containing identical component values for entity `7`
- **WHEN** a variable of type `ComponentStore(i32)` is bound first via `sparseSetStore` and then via `denseSparseSetStore`
- **THEN** `get(7)`, `denseSlice()`, `entitySlice()`, `insert`, and `remove` exhibit identical behavior without recompiling or changing the system

#### Scenario: RingBufferedSparseSet adapter targets the active write array
- **GIVEN** a `RingBufferedSparseSet(T, N)` adapted via `ringBufferedSparseSetStore` or `.componentStore()`
- **WHEN** a system calls `denseSlice()`, `get(id)`, `insert`, or `remove` through `ComponentStore(T)`
- **THEN** `denseSlice()` returns `writeSlice()` (the current write array `values[write_idx].items`)
- **AND** `entitySlice()` returns the shared dense entity-ID slice

---

### Requirement: SparseSet(T) Default Per-Entity Store
`SparseSet(comptime T: type)` SHALL store components in an SoA dense pair (`entity_ids: ArrayListUnmanaged(EntityIdType)`, `values: ArrayListUnmanaged(T)`) indexed by a hash-map sparse index (`AutoHashMapUnmanaged(EntityIdType, EntityIdType)`), exporting `pub const Elem = T`, `mutation_count: usize`, and `group_hook: ?GroupHook = null`.

#### Scenario: Insert differentiates structural addition from value-only update
- **GIVEN** a `SparseSet(T)` with an optional `group_hook`
- **WHEN** `insert(entity_id, value)` is called for an entity already present
- **THEN** `values.items[idx]` is overwritten in place without incrementing `mutation_count`, without allocating, and without firing `group_hook.on_after_insert`
- **WHEN** `insert(entity_id, value)` is called for a new entity
- **THEN** capacity is reserved on `entity_ids`, `values`, and `sparse` before any mutation (leaving state clean on `error.OutOfMemory`)
- **AND** `mutation_count` is incremented, the entity and value are appended, `sparse` is updated, and `group_hook.on_after_insert` is invoked if installed

#### Scenario: Remove invokes pre-remove hook before swap-remove
- **GIVEN** a `SparseSet(T)` containing `entity_id`
- **WHEN** `remove(entity_id)` is called
- **THEN** if `group_hook` is installed, `on_before_remove` MUST be invoked while `entity_id` is still present and queryable via `has` / `indexOf`
- **AND** the dense index is re-fetched after the hook (since unpacking may permute dense slots)
- **AND** the last dense element is swap-moved into the removed slot, its sparse index entry is updated, `entity_ids` and `values` are popped, `mutation_count` is incremented, and `true` is returned
- **AND** removing an absent entity returns `false` without calling hooks

#### Scenario: swapDense permutes slots without firing hooks
- **GIVEN** a `SparseSet(T)` with elements at dense indices `i` and `j`
- **WHEN** `swapDense(i, j)` is called
- **THEN** if `i == j` it is a no-op
- **AND** otherwise it swaps `entity_ids[i]` with `entity_ids[j]`, swaps `values[i]` with `values[j]`, and updates both entities' sparse index entries
- **AND** it MUST NOT invoke `group_hook`

#### Scenario: clear panics on hooked stores while clearUnchecked bypasses the guard
- **GIVEN** a `SparseSet(T)` with `group_hook != null`
- **WHEN** `clear()` is called directly
- **THEN** execution MUST panic (`@panic`) to prevent desynchronizing group size
- **WHEN** `clearUnchecked()` is called (used by `World.clearGroup`)
- **THEN** `sparse`, `entity_ids`, and `values` are cleared retaining capacity and `mutation_count` is incremented without panicking

#### Scenario: Memory pressure pass doubles dense capacity at 80% utilization
- **GIVEN** a `SparseSet(T)` with current capacity `cap` and length `len`
- **WHEN** `tickPressurePass(entity_budget)` is called
- **THEN** `entity_budget` is ignored
- **AND** if `cap == 0`, total capacity is ensured for at least `8`
- **AND** if `len * 10 >= cap * 8`, total capacity is ensured for at least `cap * 2`
- **AND** otherwise no reallocation occurs

---

### Requirement: DenseSparseSet(T) Flat-Sparse Backend
`DenseSparseSet(comptime T: type)` SHALL use a flat `ArrayListUnmanaged(EntityIdType)` sparse index where absent slots hold `EMPTY = maxInt(EntityIdType)`, paired with parallel `entity_ids` and `values` dense arrays and `mutation_count`.

#### Scenario: Dual memory pressure pass maintains sparse coverage and dense headroom
- **GIVEN** a `DenseSparseSet(T)` and an `entity_budget`
- **WHEN** `tickPressurePass(entity_budget)` is called
- **THEN** if `entity_budget > sparse.items.len`, `sparse` grows to `@min(entity_budget * 2, maxInt(EntityIdType))` and newly exposed slots are filled with `EMPTY`
- **AND** independently, if dense `cap == 0` or `len * 10 >= cap * 8`, `entity_ids` and `values` grow to `8` or `cap * 2`

#### Scenario: Insert asserts sparse coverage and rolls back on allocation failure
- **GIVEN** a `DenseSparseSet(T)` whose sparse array has length `S`
- **WHEN** `insert(entity_id, value)` is called
- **THEN** `entity_id < S` MUST hold (checked via `std.debug.assert`)
- **AND** existing entities update in place while new entities append to `entity_ids` and `values` (with `errdefer` rollback on OOM) and record the dense index in `sparse[entity_id]`

#### Scenario: Remove and clear reset flat sparse slots to EMPTY
- **GIVEN** a `DenseSparseSet(T)` containing entities
- **WHEN** `remove(entity_id)` removes a present entity
- **THEN** `sparse[entity_id]` is set to `EMPTY`, swap-remove updates the moved entity's `sparse` slot, and `true` is returned
- **WHEN** `clear()` is called
- **THEN** every currently dense entity's `sparse` entry is reset to `EMPTY`, dense arrays clear retaining capacity, and `mutation_count` is incremented

---

### Requirement: RingBufferedSparseSet(T, N) Multi-Tick History Backend
`RingBufferedSparseSet(comptime T: type, comptime N: usize)` SHALL require `comptime N >= 2`, maintain `N` parallel equal-length dense value arrays behind one hash sparse index and one `entity_ids` list, and track `write_idx: usize`.

#### Scenario: Authoritative insert writes all N value arrays
- **GIVEN** a `RingBufferedSparseSet(T, N)`
- **WHEN** `insert(entity_id, value)` is called for a new entity
- **THEN** capacity is reserved across `entity_ids`, all `N` value arrays, and `sparse` before mutation, and `value` is appended to all `N` value arrays
- **WHEN** `insert(entity_id, value)` is called for an already-present entity
- **THEN** `value` overwrites slot `idx` across all `N` value arrays (preventing interpolation artifacts on authoritative resets/teleports)

#### Scenario: Remove keeps all N value arrays synchronized
- **GIVEN** a `RingBufferedSparseSet(T, N)` with multiple entities
- **WHEN** `remove(entity_id)` removes an entity
- **THEN** swap-remove executes in lockstep across `entity_ids` and every array in `values[0..N]` so all `N` arrays maintain identical lengths and alignment

#### Scenario: advance seeds next write array and rotates write_idx
- **GIVEN** a `RingBufferedSparseSet(T, N)` after a simulation tick has mutated `values[write_idx]`
- **WHEN** `advance()` is called
- **THEN** `values[write_idx].items` is copied via `@memcpy` into `values[(write_idx + 1) % N].items`
- **AND** `write_idx` becomes `(write_idx + 1) % N`

#### Scenario: Observer slice accessors expose current and previous ticks
- **GIVEN** a `RingBufferedSparseSet(T, N)`
- **WHEN** a render system calls `currentSlice()` and `previousSlice()`
- **THEN** `currentSlice()` returns `values[write_idx].items`
- **AND** `previousSlice()` returns `values[(write_idx + N - 1) % N].items`
- **AND** `get(id)` / `getConst(id)` / `writeSlice()` address `values[write_idx]`

#### Scenario: Memory pressure pass grows sparse and all N dense arrays at 80%
- **GIVEN** a `RingBufferedSparseSet(T, N)`
- **WHEN** `tickPressurePass(entity_budget)` is called with `cap == 0` or `len * 10 >= cap * 8`
- **THEN** `ensureTotalCapacity` is called for `8` (when `cap == 0`) or `cap * 2` across `sparse`, `entity_ids`, and all `N` value arrays

---

### Requirement: DoubleBufferedSparseSet(T) Ping-Pong Store
`DoubleBufferedSparseSet(comptime T: type)` SHALL wrap two `SparseSet(T)` instances (`stores: [2]SparseSet(T)`), a 1-bit `back_idx: u1`, and a deferred `pending: ArrayListUnmanaged(Command)` queue supporting `.add` and `.remove` commands.

#### Scenario: Back buffer mutations stay isolated from front buffer until swap
- **GIVEN** a `DoubleBufferedSparseSet(T)` with initial values inserted via `insert` (written to both buffers)
- **WHEN** a system mutates `backBuffer().values.items` in place
- **THEN** `frontBuffer()` continues to expose the prior snapshot until `swap()` (or its alias `advance()`) is called
- **AND** after `swap()`, `frontBuffer()` exposes the mutated buffer and `backBuffer()` becomes the alternate store

#### Scenario: Deferred queueAdd and queueRemove apply in submission order on swap
- **GIVEN** a `DoubleBufferedSparseSet(T)` with queued `queueAdd` and `queueRemove` operations
- **WHEN** checked prior to `swap()`
- **THEN** neither `frontBuffer()` nor `backBuffer()` reflects the queued operations
- **WHEN** `swap()` (or `advance()`) executes
- **THEN** all `pending` commands are applied to both internal stores in FIFO submission order (`add` then `remove` leaves the entity absent; `remove` then `add` leaves the updated value in both buffers), `pending` is cleared retaining capacity, and `back_idx` flips via `^= 1`
- **AND** if an internal `insert` fails with OOM during `swap()`, `swap()` panics (`@panic`)

#### Scenario: Immediate insert, remove, and memory pressure pass operate on both buffers
- **GIVEN** a `DoubleBufferedSparseSet(T)`
- **WHEN** `insert(id, value)` is called
- **THEN** both `stores[0]` and `stores[1]` receive `value` (rolling back `stores[0]` via `errdefer` if `stores[1].insert` fails)
- **WHEN** `remove(id)` is called
- **THEN** `id` is removed immediately from both `stores[0]` and `stores[1]`
- **WHEN** `tickPressurePass(entity_budget)` is called
- **THEN** `tickPressurePass(entity_budget)` runs on both `stores[0]` and `stores[1]`

---

### Requirement: SingletonStore(T) Global Optional Value
`SingletonStore(comptime T: type)` SHALL store an optional global value (`value: ?T = null`) with World-compatible no-op `init(allocator)` and `deinit()` methods, omitting `remove` and `tickPressurePass` so `World` skips per-entity sweeps and memory pressure passes.

#### Scenario: Select copies by value and deselect clears
- **GIVEN** a `SingletonStore(T)` initialized empty (`hasSelection() == false`, `getItem() == null`)
- **WHEN** `select(&val)` is called and the caller subsequently mutates `val`
- **THEN** `hasSelection()` returns `true` and `getItem().?.*` retains the copied value unaffected by external mutation
- **AND** `getMutableItem()` returns `?*T` allowing in-place mutation inside the store
- **WHEN** `deselect()` is called
- **THEN** `hasSelection()` returns `false` and `getItem()` returns `null`

---

### Requirement: SlidingWindow(T, capacity) Fixed-Capacity Chronological Ring
`SlidingWindow(comptime T: type, comptime capacity: usize)` SHALL require `comptime capacity > 0` (emitting `@compileError` if `capacity == 0`) and provide an allocation-free fixed-size ring ordered oldest → newest.

#### Scenario: Push fills to capacity then overwrites oldest sample
- **GIVEN** a `SlidingWindow(u32, 3)`
- **WHEN** values `1`, `2`, `3`, `4` are pushed sequentially
- **THEN** `isFull()` is `true`, `len()` is `3`, `get(0)` is `2`, `get(1)` is `3`, `get(2)` is `4`, and `latest()` is `4`
- **AND** `copyChronological(&out)` writes `[2, 3, 4]` and returns `3`

#### Scenario: setLatest and clear update ring state safely
- **GIVEN** a `SlidingWindow(i32, 3)`
- **WHEN** `setLatest(x)` is called while empty
- **THEN** it is a no-op
- **WHEN** `setLatest(25)` is called after pushing `10` and `20`
- **THEN** `get(0)` remains `10` and `get(1)` becomes `25`
- **WHEN** `clear()` is called
- **THEN** `isEmpty()` is `true`, `len()` is `0`, and `latest()` returns `null`

---

### Requirement: Internal Dense-Prefix Sorter (Unexported)
`src/store/sparse_set_sort.zig` SHALL provide the internal `SparseSetGroupSorter(comptime T: type)` utility whose `sort(store: *SparseSet(T), entities: []const EntityIdType) void` reorders `store` in `O(entities.len)` via `swapDense` so `entities[0..n]` occupy dense slots `[0..n]` in exact order while unlisted entities remain in the suffix. Every ID in `entities` MUST be present in `store` (absent IDs panic on `.?`).

#### Scenario: Sorting a store by a subset's entity order aligns the dense prefix
- **GIVEN** a `SparseSet(f32)` containing entities `{1, 2, 3}`
- **WHEN** `SparseSetGroupSorter(f32).sort(&store, &.{ 3, 2 })` is called
- **THEN** `store.entity_ids.items[0..2]` equals `{ 3, 2 }`
- **AND** `store.getConst(1)`, `store.getConst(2)`, and `store.getConst(3)` all return their original values

## Traceability & Notes

- **Exports**: `ComponentStore`, `sparseSetStore`, `denseSparseSetStore`, `ringBufferedSparseSetStore`, `SparseSet`, `GroupHook`, `DenseSparseSet`, `RingBufferedSparseSet`, `DoubleBufferedSparseSet`, `SingletonStore`, `SlidingWindow` (`src/root.zig:18-34`).
- **Non-exported**: `SparseSetGroupSorter` (`src/store/sparse_set_sort.zig`, tests still included via `src/root.zig:53`).
- **Backend capability matrix**:
  - `componentStore()`: `SparseSet`, `DenseSparseSet`, `RingBufferedSparseSet` (NOT `DoubleBufferedSparseSet`).
  - `clear()`: `SparseSet` (panics if hooked), `DenseSparseSet` (NOT `RingBufferedSparseSet` or `DoubleBufferedSparseSet`).
  - `FullOwning` eligible: `SparseSet` ONLY.
  - `query` / `queryExclude` eligible: `SparseSet` and `DenseSparseSet` ONLY.
  - `SlidingWindow`: standalone value type without `init(allocator)` / `deinit()`; not directly usable as a `World` `Stores` field unless wrapped.
- **Doc vs code note**: `SparseSet.clear` calls `@panic(...)` unconditionally (all build modes), whereas `docs/01-data-storage.md` describes it as panicking "in safe builds".
