# Spec Delta

## Purpose

Defines the core ECS component storage primitives (`SparseSet(T)` and `Singleton(T)`), their memory safety and locality guarantees, unmanaged allocator semantics, and `World`/system access boundaries.

## ADDED Requirements

### Requirement: SparseSet unmanaged initialization and deinitialization
`SparseSet(T)` SHALL be an unmanaged container initialized via a zero-allocation `empty` constant and freed via `deinit(allocator)` without storing an allocator internally.

#### Scenario: Empty store requires no allocation
- **WHEN** a caller initializes a `SparseSet(T)` with `.empty` and calls `deinit(allocator)` without inserting
- **THEN** zero heap allocations occur and `count()` returns `0`

#### Scenario: Populated store releases all memory on deinit
- **WHEN** a caller inserts entities into a `SparseSet(T)` and calls `deinit(allocator)`
- **THEN** all sparse page directory, sparse page, entity ID, and value allocations are freed with zero leaks

### Requirement: SparseSet paged O(1) lookup and lazy allocation
`SparseSet(T)` SHALL map dense recycled `EntityIdType` keys to dense array indices via a paged sparse array providing O(1) non-hashing lookup (`contains`, `get`, `getMut`, `indexOf`) while allocating sparse pages lazily on demand.

#### Scenario: Lookup on unallocated page returns absent
- **WHEN** a caller invokes `contains(id)`, `get(id)`, `getMut(id)`, or `indexOf(id)` for an entity ID whose sparse page has not been allocated
- **THEN** `contains(id)` returns `false` and `get`, `getMut`, and `indexOf` return `null` without allocating

#### Scenario: Rare component allocates only touched pages
- **WHEN** a single entity is inserted into a `SparseSet(T)`
- **THEN** only the sparse page covering that entity ID and the page directory entry are allocated rather than an array spanning all unused pages

#### Scenario: Random access returns const or mutable pointers by receiver constness
- **WHEN** a caller invokes `get(id)` on `*const SparseSet(T)` or `getMut(id)` on `*SparseSet(T)` for a present entity
- **THEN** `get(id)` returns `?*const T` and `getMut(id)` returns `?*T` pointing to the stored component value

### Requirement: SparseSet upsert and strong OOM atomicity
`SparseSet(T).insert(allocator, entity_id, value)` SHALL insert new entities or overwrite existing component values in place, and SHALL leave the store completely unchanged if any allocation fails with `error.OutOfMemory`.

#### Scenario: Value-only update does not allocate or structurally mutate
- **WHEN** `insert(allocator, entity_id, new_value)` is called for an entity ID already present in the store
- **THEN** the stored value is overwritten in place with zero allocations, `count()` is unchanged, existing pointers remain valid, and no structural group hook fires

#### Scenario: Allocation failure leaves store unmodified
- **WHEN** `insert(allocator, entity_id, value)` fails with `error.OutOfMemory` during sparse directory, sparse page, or dense buffer growth
- **THEN** the store returns `error.OutOfMemory` with `contains(entity_id) == false`, unchanged `count()`, unchanged dense slices, unchanged structural version, and no group hook invoked

### Requirement: SparseSet invalid sentinel entity ID rejection
`SparseSet(T)` SHALL reject the reserved invalid sentinel entity ID (`std.math.maxInt(EntityIdType)`) on insertion so an invalid sentinel cannot corrupt sparse mappings or trigger unbounded page-directory allocation.

#### Scenario: Inserting reserved sentinel ID fails cleanly
- **WHEN** `insert(allocator, std.math.maxInt(EntityIdType), value)` is called
- **THEN** insertion fails with `error.InvalidEntityId` and leaves the store unmodified

### Requirement: SparseSet swap-remove semantics
`SparseSet(T).remove(entity_id)` SHALL remove an entity in O(1) time without allocating by swapping the last dense entry into the vacated dense slot, returning `true` if removed and `false` if absent.

#### Scenario: Removing middle entity preserves remaining mappings
- **WHEN** entities A, B, and C are inserted and `remove(B)` is called
- **THEN** `remove(B)` returns `true`, `contains(B)` is `false`, `count()` is `2`, and A and C remain retrievable with their original values

#### Scenario: Removing absent entity is a no-op
- **WHEN** `remove(entity_id)` is called for an entity ID not present in the store
- **THEN** `remove` returns `false` and the store state is unchanged

### Requirement: SparseSet dense SoA slice access and immutable entity IDs
`SparseSet(T)` SHALL expose contiguous parallel Structure-of-Arrays slices via `entities()`, `values()`, and `valuesMut()`, and `entities()` MUST always return `[]const EntityIdType`.

#### Scenario: Parallel slices align element-for-element
- **WHEN** entities are inserted and removed from a `SparseSet(T)`
- **THEN** `entities().len == values().len == valuesMut().len == count()` and for every index `i`, `get(entities()[i]).?.*` equals `values()[i]`

#### Scenario: Values mutated through dense slice are visible via lookup
- **WHEN** a caller mutates elements through `valuesMut()`
- **THEN** subsequent `get(id)` and `values()` reads observe the updated values

### Requirement: SparseSet zero-sized component storage
`SparseSet(T)` SHALL support zero-sized component types (`@sizeOf(T) == 0`) with zero heap allocation for payload storage while maintaining a uniform API for membership, iteration, and groups.

#### Scenario: Tag component stores entities without payload allocation
- **WHEN** entities are inserted into `SparseSet(Tag)` where `@sizeOf(Tag) == 0`
- **THEN** `contains(id)`, `entities()`, `values()`, `get(id)`, `remove(id)`, and `count()` operate identically to sized components while allocating zero bytes for component values

### Requirement: SparseSet clear retaining capacity and clear-and-free
`SparseSet(T)` SHALL provide `clearRetainingCapacity()` to remove all entries in O(count) time while retaining dense capacity and allocated sparse pages, and `clearAndFree(allocator)` to release all heap memory and reset the store to empty.

#### Scenario: Clear retaining capacity resets membership and keeps buffers warm
- **WHEN** a populated ungrouped `SparseSet(T)` has `clearRetainingCapacity()` called
- **THEN** `count()` becomes `0`, `contains(id)` is `false` for all previously inserted entities, and dense capacity is retained

#### Scenario: Clear and free releases all allocations
- **WHEN** a populated ungrouped `SparseSet(T)` has `clearAndFree(allocator)` called
- **THEN** `count()` becomes `0`, all sparse and dense allocations are freed, and the store remains reusable for future insertions

#### Scenario: Clearing a group-owned store directly panics
- **WHEN** `clearRetainingCapacity()` or `clearAndFree(allocator)` is called directly on a `SparseSet(T)` with an installed group hook
- **THEN** the call panics to prevent desynchronizing group prefix state

### Requirement: SparseSet explicit capacity pre-allocation
`SparseSet(T)` SHALL provide `ensureTotalCapacity(allocator, capacity)` to pre-allocate dense storage capacity on demand, and `World` MUST NOT perform hidden per-tick automatic capacity doubling.

#### Scenario: Pre-allocated dense capacity avoids reallocation up to target count
- **WHEN** a caller invokes `ensureTotalCapacity(allocator, N)` on a `SparseSet(T)`
- **THEN** dense storage holds capacity for at least `N` entries before inserting

### Requirement: SparseSet dense permutation and group hook contract
`SparseSet(T)` SHALL provide `swapDense(i, j)` to permute dense slots while keeping sparse mappings consistent without invoking group hooks, and SHALL invoke an installed optional `GroupHook` after structural inserts and before removals while the entity is still addressable.

#### Scenario: Dense permutation updates sparse index without firing hooks
- **WHEN** `swapDense(i, j)` is called on a store with or without an installed `GroupHook`
- **THEN** dense entries at `i` and `j` swap in `entities()` and `values()`, `indexOf` reflects the swapped slots, and neither hook callback is invoked

#### Scenario: Structural insert and remove invoke group hooks at defined points
- **WHEN** an entity is newly inserted into or removed from a hooked `SparseSet(T)`
- **THEN** `on_after_insert` runs after the entity is committed to dense and sparse storage, and `on_before_remove` runs while the entity is still present and addressable via `indexOf`

### Requirement: SparseSet pointer and slice invalidation rules
`SparseSet(T)` SHALL preserve pointer and slice validity on value-only updates, and callers MUST treat previously obtained pointers or slices as invalidated after structural `insert`, `remove`, `swapDense`, `clearRetainingCapacity`, or `clearAndFree`.

#### Scenario: Value update preserves pointer to stored component
- **WHEN** a caller obtains `p = store.get(id).?` and performs a value-only `insert(allocator, id, updated)` for the same existing `id`
- **THEN** `p` remains valid and `p.*` equals `updated`

### Requirement: SparseSet debug structural mutation detection during iteration
`SparseSet(T)` SHALL track a debug-only structural version counter that occupies zero bytes in release builds without runtime safety and increments only on committed structural mutations, and query iterators SHALL assert in safe builds that iterated stores were not structurally mutated during iteration.

#### Scenario: Structural mutation during query iteration trips safety assertion
- **WHEN** a store is structurally mutated via `insert`, `remove`, or `clearRetainingCapacity` while a `query` or `queryExclude` iterator over that store is active in a runtime-safe build
- **THEN** the next iterator step fails a safety assertion

#### Scenario: Release-fast build incurs zero version counter overhead
- **WHEN** `SparseSet(T)` is compiled in `ReleaseFast` or `ReleaseSmall`
- **THEN** the structural version field contributes zero bytes to `SparseSet(T)`

### Requirement: Singleton value-carrying storage and optionality
`Singleton(T)` SHALL store a single world-level value of type `T` directly (with `@sizeOf(Singleton(T)) == @sizeOf(T)`) and expose const-correct access via `get() *const T`, `getMut() *T`, and `set(value: T)`, using Zig's native optional type `Singleton(?T)` when absence is valid.

#### Scenario: Non-optional singleton provides direct non-null access
- **WHEN** a caller accesses `Singleton(Wallet)` via `get()` on `*const` or `getMut()` on `*`
- **THEN** `get()` returns `*const Wallet` and `getMut()` returns `*Wallet` without optional unwrapping

#### Scenario: Optional singleton starts null and updates cleanly
- **WHEN** a `Singleton(?EntityRef)` is default-initialized and later updated via `set(ref)` and `set(null)`
- **THEN** `get().*` is initially `null`, becomes `ref` after `set(ref)`, and returns to `null` after `set(null)`

### Requirement: Singleton comptime initialization and deinitialization
`Singleton(T)` SHALL support comptime-resolved initialization (`init(allocator)` and `initValue(value)`) and `deinit(allocator)`, automatically handling optional types, unmanaged `.empty` types, allocator-initialized types, default-initializable structs, and both `deinit()` and `deinit(allocator)` cleanup signatures.

#### Scenario: Unmanaged or allocator-owning inner type is cleaned up automatically
- **WHEN** a `Singleton(T)` wraps a type declaring `deinit()` or `deinit(allocator)` and `singleton.deinit(allocator)` is called
- **THEN** the inner type's matching `deinit` method is invoked with zero memory leaks

#### Scenario: Uninitializable non-optional type fails at compile time
- **WHEN** `Singleton(T).init(allocator)` is instantiated for a non-optional `T` that lacks `.empty`, `init(allocator)`, and complete default field values
- **THEN** compilation fails with a diagnostic directing the author to add defaults, `init`, or use `Singleton(?T)`

### Requirement: Explicit comptime store identity
Every core storage primitive SHALL declare a comptime `store_kind` (`enum { entity_store, singleton }`) and `Elem`, and `World` MUST dispatch per-entity lifecycle operations such as component cleanup on `destroyEntity` strictly by `store_kind == .entity_store` rather than duck-typing method names.

#### Scenario: Singleton with a remove method is not invoked on entity destruction
- **WHEN** a `Stores` struct contains a `Singleton(Wallet)` whose `Wallet` type defines `pub fn remove(self: *Wallet, amount: u32) void` and `world.destroyEntity(ref)` is called
- **THEN** `Wallet.remove` is NOT invoked and only `.entity_store` fields are swept for the destroyed entity

### Requirement: Direct concrete store access and World EntityRef boundary
Systems SHALL access stores directly through concrete typed pointers (`*SparseSet(T)` / `*const SparseSet(T)` and `*Singleton(T)` / `*const Singleton(T)`) without a runtime `ComponentStore` vtable, and all `World` component helper methods (`getComponent`, `addComponent`, `removeComponent`) SHALL accept `EntityRef` and enforce `isAlive(ref)`.

#### Scenario: World rejects component mutation for a stale EntityRef
- **WHEN** an entity is destroyed and `world.addComponent(stale_ref, &world.stores.health, 10)` or `world.removeComponent(stale_ref, &world.stores.health)` is called
- **THEN** `addComponent` returns `error.StaleEntity` without inserting into the store, and `removeComponent` performs no removal

#### Scenario: Group view entity slice is immutable
- **WHEN** a system calls `group_view.groupSlice()` on a `FullOwningGroup`
- **THEN** the returned `entities` field has type `[]const EntityIdType`
