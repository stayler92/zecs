# Spec Delta

## ADDED Requirements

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

## MODIFIED Requirements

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
