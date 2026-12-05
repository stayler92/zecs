# Queries Specification

## Purpose

Defines comptime-resolved multi-component intersection iterators (`query`, `queryExclude`, and `makeQueries`) over `Stores` structs containing `SparseSet` or `DenseSparseSet` fields.

**Authoritative sources**: `src/query/query.zig`, `src/world.zig` (query test suite), `docs/03-systems.md`, `docs/appendix-store-backends.md`.

## Requirements

### Requirement: Comptime Component-Type-to-Store Resolution
`makeQueries(Stores).storeFieldIndexFor(comptime C: type) usize` SHALL resolve a component type `C` at comptime to the first field index in `Stores` whose exact type is `SparseSet(C)` or `DenseSparseSet(C)`. If no matching field exists, compilation MUST fail with `@compileError("Component " ++ @typeName(C) ++ " not registered in Stores")`.

`RingBufferedSparseSet(C, N)`, `DoubleBufferedSparseSet(C)`, and `SingletonStore(C)` are NOT matched by `storeFieldIndexFor`.

#### Scenario: Unregistered or unsupported store backend fails at comptime
- **GIVEN** a `Stores` struct lacking `SparseSet(Foo)` and `DenseSparseSet(Foo)` (even if `RingBufferedSparseSet(Foo, 2)` exists)
- **WHEN** `query(&world.stores, &.{Foo})` is compiled
- **THEN** compilation fails with `@compileError` indicating `Foo` is not registered in `Stores`

---

### Requirement: Query Inclusion Intersection Semantics
`query(stores, comptime Components: []const type)` SHALL require `Components.len >= 1` (else `@compileError`) and return an iterator whose `next() ?Result` yields every entity present in **all** stores corresponding to `Components`, and `null` once exhausted.

The `Result` struct SHALL have fields:
- `entity: EntityIdType`
- `c0: *Components[0]`, `c1: *Components[1]`, ..., `c{k-1}: *Components[k-1]`

Field indices `c0..c{k-1}` MUST correspond to the order of `Components` in the query call, independent of field declaration order in `Stores`. Returned component pointers MUST allow in-place mutation.

#### Scenario: Multi-component query yields only the intersection with mutable pointers
- **GIVEN** entity `1` with `Health(10)` and `Speed(1.5)`, and entity `2` with only `Health(20)`
- **WHEN** iterating `query(&world.stores, &.{ Health, Speed })`
- **THEN** `next()` yields `{ .entity = 1, .c0 = &health_1, .c1 = &speed_1 }` followed by `null`
- **AND** mutating `r.c0.*` writes directly to `world.stores.health`

#### Scenario: Requested component order determines c0/c1 mapping
- **GIVEN** `Stores` declaring `health` before `speed` and entity `1` having both
- **WHEN** `query(&world.stores, &.{ Speed, Health })` is iterated
- **THEN** `r.c0` has type `*Speed` and `r.c1` has type `*Health`

#### Scenario: Empty world yields null immediately
- **GIVEN** a `Stores` instance with no inserted components
- **WHEN** `query(&world.stores, &.{Health}).next()` is called
- **THEN** it returns `null` immediately

---

### Requirement: Smallest-Store Iteration Driver Selection
When constructing a `Query` or `QueryExclude` iterator, the implementation SHALL inspect `getCount()` across all included stores and select the included store with the minimum element count as the iteration driver (`driver_ids = driver_store.entity_ids.items`).

#### Scenario: Smallest included store drives the probe loop
- **GIVEN** `health` containing 4 entities `{1, 2, 3, 4}` and `speed` containing 1 entity `{3}`
- **WHEN** `query(&world.stores, &.{ Health, Speed })` is constructed
- **THEN** `driver_ids` references `speed.entity_ids.items` (length 1)
- **AND** `next()` probes only entity `3` and yields `{ .entity = 3, .c0 = &3, .c1 = &9.0 }`

---

### Requirement: Exclusion Filtering (queryExclude)
`queryExclude(stores, comptime Include: []const type, comptime Exclude: []const type)` SHALL:
1. Require `Include.len >= 1` (else `@compileError`).
2. Reject at comptime any type `T` that appears in both `Include` and `Exclude` with `@compileError("Component " ++ @typeName(T) ++ " appears in both Include and Exclude")`.
3. Resolve every type in `Include` and `Exclude` via `storeFieldIndexFor`.
4. Yield entities present in **all** `Include` stores and **none** of the `Exclude` stores, returning `{ entity, c0, ... }` for `Include` components only.

#### Scenario: Single and multiple exclusions filter matching entities
- **GIVEN** entity `1` with `{Health, Speed, Armor}`, entity `2` with `{Health, Speed}`, and entity `3` with `{Health}`
- **WHEN** `queryExclude(&world.stores, &.{Health}, &.{ Speed, Armor })` is iterated
- **THEN** only entity `3` is yielded

#### Scenario: Empty exclude slice matches query behavior
- **GIVEN** entities `1` and `2` with `Health`
- **WHEN** `queryExclude(&world.stores, &.{Health}, &.{})` is iterated
- **THEN** it yields the exact same entities as `query(&world.stores, &.{Health})`

#### Scenario: All included entities excluded yields null
- **GIVEN** entities `1` and `2` each having both `Health` and `Speed`
- **WHEN** `queryExclude(&world.stores, &.{Health}, &.{Speed}).next()` is called
- **THEN** it returns `null`

## Traceability & Notes

- **Exports**: `query`, `queryExclude`, `makeQueries` (`src/root.zig:36-38`, `src/query/query.zig:8-269`).
- **Unit tests**: `src/world.zig:610-754`.
- **Performance guidance**: Hot loops over multi-component sets that already have a `FullOwning` group SHOULD iterate `view.groupSlice()` directly instead of `query`.
- **Note**: If a `Stores` struct contains two fields of the same `SparseSet(C)` type, `storeFieldIndexFor(C)` resolves to the first matching field in `Stores` declaration order.
