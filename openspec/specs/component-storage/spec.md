# component-storage Specification

## Purpose

Defines the core ECS component storage primitives (`SparseSet(T)` and `Singleton(T)`), their memory safety and locality guarantees, unmanaged allocator semantics, and `World`/system access boundaries.

## Requirements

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
- **THEN** the stored value is overwritten in place with zero allocations, `count()` is unchanged, existing pointers remain valid, and `structuralVersion()` does not increment

#### Scenario: Allocation failure leaves store unmodified
- **WHEN** `insert(allocator, entity_id, value)` fails with `error.OutOfMemory` during sparse directory, sparse page, or dense buffer growth
- **THEN** the store returns `error.OutOfMemory` with `contains(entity_id) == false`, unchanged `count()`, unchanged dense slices, and unchanged structural version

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
- **WHEN** a populated `SparseSet(T)` has `clearRetainingCapacity()` called
- **THEN** `count()` becomes `0`, `contains(id)` is `false` for all previously inserted entities, and dense capacity is retained

#### Scenario: Clear and free releases all allocations
- **WHEN** a populated `SparseSet(T)` has `clearAndFree(allocator)` called
- **THEN** `count()` becomes `0`, all sparse and dense allocations are freed, and the store remains reusable for future insertions

### Requirement: SparseSet explicit capacity pre-allocation
`SparseSet(T)` SHALL provide `ensureTotalCapacity(allocator, capacity)` to pre-allocate dense storage capacity on demand, and `World` MUST NOT perform hidden per-tick automatic capacity doubling.

#### Scenario: Pre-allocated dense capacity avoids reallocation up to target count
- **WHEN** a caller invokes `ensureTotalCapacity(allocator, N)` on a `SparseSet(T)`
- **THEN** dense storage holds capacity for at least `N` entries before inserting

### Requirement: SparseSet dense permutation
`SparseSet(T)` SHALL provide `swapDense(i, j)` to permute dense slots while keeping sparse mappings consistent.

#### Scenario: Dense permutation updates sparse index consistently
- **WHEN** `swapDense(i, j)` is called on a `SparseSet(T)`
- **THEN** dense entries at `i` and `j` swap in `entities()` and `values()`, and `indexOf` reflects the swapped slots

### Requirement: SparseSet capacity-retaining copyFrom
`SparseSet(T)` SHALL provide `copyFrom(allocator, src: *const SparseSet(T))` to replace its contents with an exact copy of `src` while preserving exact dense ordering (`entities()` and `values()`), retaining dense capacity and warm sparse pages for zero-allocation steady-state reuse, handling self-copy (`self == src`) as a no-op, supporting zero-sized component types (`@sizeOf(T) == 0`), and leaving the destination logically unchanged if any allocation fails with `error.OutOfMemory`.

#### Scenario: copyFrom preserves exact dense order and sparse lookups across pages
- **WHEN** `src` contains entities inserted and swapped across multiple sparse pages and `try dst.copyFrom(allocator, &src)` is called
- **THEN** `dst.entities()` and `dst.values()` match `src.entities()` and `src.values()` element-for-element in the same dense order, `dst.indexOf(id)` and `dst.get(id)` match `src` for every present entity, and any entities previously only in `dst` are no longer present

#### Scenario: copyFrom reuses warm dense capacity and sparse pages with zero allocations
- **WHEN** `dst` has previously captured or held entries covering the target entity count and sparse pages and `dst.copyFrom(failing_zero_alloc, &src)` is called
- **THEN** `copyFrom` succeeds with zero heap allocations

#### Scenario: copyFrom supports zero-sized components and self-copy
- **WHEN** `copyFrom` is called on a `SparseSet(Tag)` where `@sizeOf(Tag) == 0`, or called with `dst == &dst`
- **THEN** zero-sized stores copy entity membership and dense order with zero payload allocations, and self-copy returns cleanly without mutating the store or bumping `structuralVersion()`

#### Scenario: copyFrom maintains strong OOM atomicity on allocation failure
- **WHEN** `dst.copyFrom(allocator, &src)` fails with `error.OutOfMemory` while growing dense capacity, page directory capacity, or sparse pages
- **THEN** `dst` returns `error.OutOfMemory` with its prior `count()`, `entities()`, `values()`, `contains()`, `get()`, and `structuralVersion()` completely unchanged and zero leaked memory

### Requirement: SparseSet pointer and slice invalidation rules
`SparseSet(T)` SHALL preserve pointer and slice validity on value-only updates, and callers MUST treat previously obtained pointers or slices as invalidated after structural `insert`, `remove`, `swapDense`, `copyFrom`, `clearRetainingCapacity`, or `clearAndFree`.

#### Scenario: Value update preserves pointer to stored component
- **WHEN** a caller obtains `p = store.get(id).?` and performs a value-only `insert(allocator, id, updated)` for the same existing `id`
- **THEN** `p` remains valid and `p.*` equals `updated`

### Requirement: SparseSet debug structural mutation tracking
`SparseSet(T)` SHALL track a debug-only structural version counter that occupies zero bytes in release builds without runtime safety and increments only on committed structural mutations, enabling runtime-safe drift detection on group-owned stores.

#### Scenario: Committed structural mutations increment structuralVersion in safe builds
- **WHEN** a store is structurally mutated via `insert` (new entity), `remove`, `swapDense`, `copyFrom` (non-self), `clearRetainingCapacity`, or `clearAndFree` in a runtime-safe build
- **THEN** `structuralVersion()` increments, whereas value-only `insert` updates and self-copy leave `structuralVersion()` unchanged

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

#### Scenario: Default-initializable struct with non-allocator init falls back to default initialization
- **WHEN** `Singleton(T).init(allocator)` is instantiated for a default-initializable struct `T` that declares a non-allocator `init` constructor (such as `init(seed: u64)`)
- **THEN** `Singleton(T).init(allocator)` skips the non-matching `init` declaration and initializes `T` with its default field values (`.{}`)

#### Scenario: Uninitializable non-optional type fails at compile time
- **WHEN** `Singleton(T).init(allocator)` is instantiated for a non-optional `T` that lacks `.empty`, `init(allocator)`, and complete default field values
- **THEN** compilation fails with a diagnostic directing the author to add defaults, `init`, or use `Singleton(?T)`

### Requirement: Explicit comptime store identity
Every core storage primitive SHALL declare a comptime `store_kind` (`enum { entity_store, singleton }`) and `Elem`, and `World` MUST dispatch per-entity lifecycle operations such as component cleanup on `destroyEntity` strictly by `store_kind == .entity_store` rather than duck-typing method names.

#### Scenario: Singleton with a remove method is not invoked on entity destruction
- **WHEN** a `Stores` struct contains a `Singleton(Wallet)` whose `Wallet` type defines `pub fn remove(self: *Wallet, amount: u32) void` and `world.destroyEntity(ref)` is called
- **THEN** `Wallet.remove` is NOT invoked and only `.entity_store` fields are swept for the destroyed entity

### Requirement: Direct concrete store access and World EntityRef boundary
Systems SHALL access stores directly through concrete typed pointers or views without a runtime `ComponentStore` vtable, and all `World` component helper methods (`getComponent`, `addComponent`, `removeComponent`) SHALL accept `EntityRef` and enforce `isAlive(ref)`.

#### Scenario: World rejects component mutation for a stale EntityRef
- **WHEN** an entity is destroyed and `world.addComponent(stale_ref, .health, 10)` or `world.removeComponent(stale_ref, .health)` is called
- **THEN** `addComponent` returns `error.StaleEntity` without inserting into the store, and `removeComponent` performs no removal

#### Scenario: Group view entity slice is immutable
- **WHEN** a system calls `group_view.groupSlice()` on a `FullOwningGroup`
- **THEN** the returned `entities` field has type `[]const EntityIdType`
