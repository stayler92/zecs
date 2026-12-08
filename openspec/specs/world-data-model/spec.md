# world-data-model Specification

## Purpose

Defines the pure-data `World(Config)` container, uniform store validation, unpinned value initialization, hook-free comptime `FullOwning` group maintenance, atomic entity ID reservation, subset-typed deferred `Commands(SubsetStores)`, and explicit `MergeStructs` schema composition.

## Requirements

### Requirement: Single pure-data World configuration type
`World(Config)` SHALL be parameterized by a single comptime configuration specifying `.stores` (a struct type) and optional `.groups` (defaulting to `Empty`), and SHALL contain only entity registry state, component/singleton stores, and group metadata without owning systems, render systems, or execution methods (`tick`, `render`, `advanceRingBuffers`).

#### Scenario: World configured without groups defaults to Empty
- **WHEN** a caller declares `World(.{ .stores = MyStores })` without specifying `.groups`
- **THEN** compilation succeeds with zero groups and the world initializes and deinitializes cleanly

#### Scenario: World configured with stores and groups compiles cleanly
- **WHEN** a caller declares `World(.{ .stores = MyStores, .groups = MyGroups })` with valid `FullOwning` groups
- **THEN** compilation succeeds and group views are accessible via `world.groupView(.group_name)`

### Requirement: Uniform store validation on World
Every field of `Config.stores` SHALL declare a comptime `store_kind` of `.entity_store` or `.singleton` (such as `SparseSet(T)` or `Singleton(T)`), and `World(Config)` MUST reject non-store field types at compile time.

#### Scenario: Non-store field in Stores fails compilation
- **WHEN** a caller defines a `Stores` struct containing a field without `store_kind` (such as a plain struct or `ArrayList`) and instantiates `World(.{ .stores = Stores })`
- **THEN** compilation fails with a diagnostic stating that every `Stores` field must be a `SparseSet(T)` or `Singleton(T)`

#### Scenario: World initializes and deinitializes all stores uniformly
- **WHEN** `var world = MyWorld.init(allocator); defer world.deinit();` runs for a `World` containing both `SparseSet(T)` and `Singleton(T)` fields
- **THEN** every entity store starts empty, every singleton initializes via `Singleton(T).init(allocator)`, and `deinit()` frees all store, entity-generation, and recycled-ID allocations with zero leaks

### Requirement: Unpinned value initialization for World
`World(Config).init(allocator)` SHALL return a live `World` by value with zero internal self-referential pointers, allowing the `World` value to be moved safely before any external borrows are taken.

#### Scenario: World returned from a helper function operates with groups intact
- **WHEN** a helper function constructs `return MyGroupWorld.init(allocator);` by value and the caller creates entities, adds grouped components, and reads `groupView(.movers).groupSlice()`
- **THEN** all operations succeed without dangling pointers and the packed group prefix contains the expected entities

### Requirement: Hook-free comptime FullOwning group maintenance
`SparseSet(T)` SHALL NOT store a runtime `GroupHook` callback, and `World` structural operations (`addComponent`, `removeComponent`, `destroyEntity`, `clearGroup`, `flushCommands`) SHALL maintain `FullOwning` group prefixes incrementally in O(1) per mutated entity using comptime-resolved group ownership.

#### Scenario: Adding and removing components through World packs and unpacks groups in O(1)
- **WHEN** an entity receives all components of a `FullOwning(.{ .pos, .vel })` group via `world.addComponent(ref, .pos, ...)` and `world.addComponent(ref, .vel, ...)`
- **THEN** the entity is packed into the aligned prefix `[0..size)` of both stores, `groupView(.movers).size()` increments by 1, and removing either component via `world.removeComponent` or `world.destroyEntity` unpacks the entity and decrements `size()` by 1

#### Scenario: Clearing a group resets all owned stores and group size
- **WHEN** `world.clearGroup(.movers)` is called on a populated group
- **THEN** every store owned by `.movers` has `count() == 0` with dense capacity retained and `groupView(.movers).size() == 0`

#### Scenario: Explicit syncGroups reconciles bulk raw store loads
- **WHEN** a caller bulk-inserts entities directly into raw grouped `SparseSet`s and then invokes `world.syncGroups()`
- **THEN** every `FullOwning` group's packed prefix `[0..size)` contains exactly the entities possessing all owned components of that group with aligned dense indices

#### Scenario: Safe builds detect unmediated raw structural mutation on grouped stores
- **WHEN** a caller mutates a group-owned `SparseSet` directly via `world.stores.pos.insert(...)` without calling `World` methods or `world.syncGroups()`, and then accesses `world.groupView(.movers)` in a runtime-safe build
- **THEN** a safety assertion detects the structural version drift

### Requirement: Field-tag addressed World component operations
`World` component helpers (`addComponent`, `removeComponent`, `getComponent`) SHALL address entity stores by comptime field tag (e.g. `.pos`) rather than raw store pointers, enforce `EntityRef` liveness, and preserve receiver constness on `getComponent`.

#### Scenario: addComponent enforces liveness and infers component type from field tag
- **WHEN** `world.addComponent(ref, .pos, .{ .x = 1, .y = 2 })` is called with a live `EntityRef`
- **THEN** the component is inserted into `world.stores.pos` with anonymous-literal type inference, and calling `addComponent` with a stale `EntityRef` returns `error.StaleEntity` without mutating the store

#### Scenario: getComponent preserves constness and rejects stale references
- **WHEN** `world.getComponent(ref, .pos)` is called on `*World` vs `*const World`
- **THEN** `*World` yields `?*Position`, `*const World` yields `?*const Position`, and a stale `EntityRef` returns `null`

#### Scenario: Addressing a singleton or unknown field tag fails at compile time
- **WHEN** a caller passes a singleton field tag or nonexistent field tag to `world.addComponent`, `world.removeComponent`, or `world.getComponent`
- **THEN** compilation fails with a clear compile-time error

### Requirement: Atomic entity ID reservation on World
`World` SHALL support lock-free atomic entity reservation (`beginReservations` / `reserveEntity` / `commitReservations`) that returns a valid-to-be `EntityRef` immediately across concurrent threads, reusing previously recycled entity IDs lock-free where available before incrementing the monotonic entity counter.

#### Scenario: Concurrent reservations yield unique EntityRefs reusing recycled slots
- **WHEN** `World` has recycled entity IDs and multiple reservations are issued via `reserveEntity()` (concurrently or sequentially) followed by `commitReservations()`
- **THEN** every reserved `EntityRef` has a distinct ID, recycled IDs are reused with their bumped even generations, all reserved entities report `isAlive(ref) == true` after commit, and exceeding `maxInt(EntityIdType)` returns `error.TooManyEntities`

#### Scenario: Reserved entities are not reported alive until committed
- **WHEN** `EntityRef`s are obtained via `reserveEntity()` for either a recycled slot or a fresh ID before `commitReservations()` runs
- **THEN** `world.isAlive(ref)` returns `false` until `commitReservations()` completes, after which `world.isAlive(ref)` returns `true`

### Requirement: Subset-typed deferred Commands buffer
`Commands(SubsetStores)` SHALL record deferred structural operations (`spawn`, `destroy`, `add`, `remove`) into reusable flat buffers with constant struct footprint independent of component payload sizes, and `world.flushCommands(&cmds)` SHALL validate at comptime that every entity store in `SubsetStores` exists on `World` with a matching `Elem` type and replay all recorded operations in exact emission order.

#### Scenario: Commands scoped to SimStores flushes into a superset ClientWorld
- **WHEN** a `Commands(SimStores)` records `spawn`, `add(ref, .pos, .{...})`, `remove(ref, .vel)`, and `destroy(other)` and is flushed into `ClientWorld` whose `Stores` is a superset of `SimStores`
- **THEN** `ClientWorld.flushCommands(&cmds)` commits reservations, applies all operations in emission order, updates affected `FullOwning` groups, and resets `cmds` retaining capacity

#### Scenario: Commands(Empty) supports spawn and destroy on any World
- **WHEN** a `Commands(Empty)` records `spawn` and `destroy` operations and is flushed into any `World`
- **THEN** compilation succeeds and all spawns and destroys are applied cleanly

#### Scenario: Commands with a field missing or mismatched in target World fails at compile time
- **WHEN** `world.flushCommands(&cmds)` is called where `SubsetStores` declares a field absent from `World`'s `Stores` or with a different `Elem` type
- **THEN** compilation fails with a diagnostic naming the incompatible store field

#### Scenario: Commands preserves emission order and handles stale targets safely
- **WHEN** a command buffer records `add(e, .pos, v1)`, `remove(e, .pos)`, `add(e, .pos, v2)` or records `add(stale_e, .pos, v)` for an entity destroyed earlier in the same flush
- **THEN** the final state reflects the exact sequential order (`v2` present for `e`), and operations targeting a destroyed/stale entity are safely skipped without error or corruption

#### Scenario: Reusing Commands across flushes retains capacity with zero leaks
- **WHEN** a `Commands(SubsetStores)` is populated, flushed repeatedly, and finally deinitialized via `deinit(allocator)`
- **THEN** buffer capacities are retained across flushes and all allocations are freed on `deinit` with zero leaks

### Requirement: Comptime MergeStructs schema composition
`MergeStructs(tuple_of_struct_types)` SHALL produce a new struct type containing the union of all fields from the input struct types in declaration order, and MUST fail compilation if any two input structs declare a field with the same name.

#### Scenario: Merging disjoint store structs produces a valid World Stores type
- **WHEN** `const ClientStores = MergeStructs(.{ SimStores, RenderStores });` is passed to `World(.{ .stores = ClientStores })`
- **THEN** `ClientStores` exposes all fields of both `SimStores` and `RenderStores` with their original types and default values

#### Scenario: Duplicate field name across merged structs fails at compile time
- **WHEN** `MergeStructs(.{ StructA, StructB })` is instantiated where both `StructA` and `StructB` declare a field named `pos`
- **THEN** compilation fails with a diagnostic identifying the duplicate field name `pos`

### Requirement: World bulk entity reset via clearEntities()
`World` SHALL provide `try world.clearEntities()` to clear every declared `.entity_store` retaining capacity, reset every `FullOwning` group's size to `0` with synchronized structural versions (zero drift), and leave all `.singleton` stores untouched.

#### Scenario: clearEntities resets all entity stores and FullOwning groups while preserving singletons
- **WHEN** a `World` has live entities with grouped and ungrouped components plus populated `Singleton` stores, and the caller invokes `try world.clearEntities()`
- **THEN** every `.entity_store` has `count() == 0` with dense capacity retained, every `FullOwning` group has `size() == 0` and `hasGroupDrift(...) == false`, and all `Singleton` values remain intact

#### Scenario: clearEntities works cleanly on an empty World and supports subsequent entity creation
- **WHEN** `try world.clearEntities()` is called on a freshly initialized `World` or called twice in a row, followed by `createEntity()` and `addComponent(...)`
- **THEN** both calls succeed without error and subsequent entities pack into `FullOwning` groups cleanly

### Requirement: World bulk event queue reset via clearEventQueues()
`World` SHALL provide `world.clearEventQueues()` to clear every `Singleton(EventQueue(T))` store on `World` retaining capacity, without mutating non-event `Singleton` stores or `.entity_store` stores.

#### Scenario: clearEventQueues clears every EventQueue singleton while preserving other stores
- **WHEN** a `World` declares multiple `Singleton(EventQueue(T))` stores alongside regular `Singleton` resources and populated `SparseSet` entity stores, and the caller invokes `world.clearEventQueues()`
- **THEN** every `EventQueue` singleton becomes empty while retaining backing buffer capacity, and all non-event singletons and entity stores remain unchanged

#### Scenario: clearEventQueues is a safe no-op when a World declares no EventQueue singletons
- **WHEN** `world.clearEventQueues()` is called on a `World` containing no `Singleton(EventQueue(T))` fields
- **THEN** compilation and execution succeed with no side effects

### Requirement: Const-compatible group member count via World.groupSize()
`World` SHALL provide `world.groupSize(.group_name)` taking `*const World` (callable on both `*World` and `*const World`) that resolves the declared `FullOwning` group at compile time, asserts zero structural drift in runtime-safe builds, and returns the packed member count.

#### Scenario: groupSize reads packed member count from *const World and tracks mutations
- **WHEN** a caller invokes `const_world.groupSize(.movers)` on a `*const World` before and after `addComponent`, `removeComponent`, `destroyEntity`, `spawn`, `clearGroup`, and `clearEntities`
- **THEN** `groupSize(.movers)` returns the exact packed prefix length matching `groupView(.movers).size()` and rejects unknown group tags at compile time

#### Scenario: groupSize enforces drift detection in runtime-safe builds
- **WHEN** a group-owned `SparseSet` is structurally mutated outside `World` without calling `syncGroups()`, and `world.groupSize(.movers)` is called in a runtime-safe build
- **THEN** the same structural version drift assertion as `groupView(.movers)` triggers

### Requirement: Selective bulk entity destruction via World.destroyAllInStore()
`World` SHALL provide `try world.destroyAllInStore(.field)` to destroy every entity currently present in the specified `.entity_store` (whether ungrouped or group-owned), clearing all of each destroyed entity's components across all stores, unpacking affected `FullOwning` groups with zero drift, bumping destroyed generations even-to-odd, and recycling their IDs while leaving non-matching entities and `.singleton` stores untouched.

#### Scenario: destroyAllInStore destroys only entities in the target store and keeps groups aligned
- **WHEN** a `World` contains entities both inside and outside `.orphan` or a group-owned store `.pos` and the caller invokes `try world.destroyAllInStore(.orphan)` or `try world.destroyAllInStore(.pos)`
- **THEN** every entity in that store is destroyed across all stores with stale `EntityRef`s invalidated (resisting ABA on recycle), non-matching entities remain alive with intact components, and all `FullOwning` groups remain packed with zero drift

#### Scenario: destroyAllInStore is OOM-safe and a no-op on empty stores
- **WHEN** `try world.destroyAllInStore(.pos)` is called on an empty store or encounters `OutOfMemory` while preallocating recycled-ID capacity
- **THEN** an empty store returns cleanly without mutation, and on `OutOfMemory` the world's entities, stores, generations, and groups remain completely unchanged

### Requirement: Ergonomic single-call entity creation via World.spawn()
`World` SHALL provide `try world.spawn(bundle)` accepting `.{}` or a named-field struct literal whose fields address `.entity_store` fields on `World`, coercing typed values, runtime anonymous struct literals, defaulted fields, nested structs, and ZST `.{}` tags, packing affected `FullOwning` groups, and rolling back completely on `OutOfMemory`.

#### Scenario: World.spawn attaches all bundle components and packs FullOwning groups
- **WHEN** a caller invokes `try world.spawn(.{ .pos = .{ .x = rx, .y = ry }, .vel = .{ .dx = 1, .dy = 2 }, .active = .{} })` with runtime variables and ZST tags (or `try world.spawn(.{})`)
- **THEN** the returned `EntityRef` is alive with all specified components inserted (defaulted fields filled) and any completed `FullOwning` group is packed with zero drift

#### Scenario: World.spawn rolls back fresh and recycled entity slots on OutOfMemory
- **WHEN** any component insertion inside `world.spawn(bundle)` fails with `OutOfMemory` (including after earlier components have already packed a `FullOwning` group)
- **THEN** all previously inserted components are removed, affected `FullOwning` groups are unpacked with zero drift, and the entity registry (`next_entity`, `generations`, `recycled`) is restored to its exact pre-call state for both fresh and recycled slots

### Requirement: Deferred bundle commands via Commands.addBundle() and Commands.spawnWithBundle()
`Commands(SubsetStores)` SHALL provide additive `addBundle(entity_ref, bundle)` and `spawnWithBundle(bundle)` methods accepting `.{}` or named-field struct literals targeting entity stores in `SubsetStores` (preserving zero-argument `spawn()`), with strong OOM atomicity that pre-reserves both `ops` and `payload` capacity before mutating buffers or reserving entity IDs.

#### Scenario: addBundle and spawnWithBundle flush typed, runtime anonymous, ZST, and align(16) components
- **WHEN** a caller records `addBundle` and `spawnWithBundle` (including `.{}` on `Commands(Empty)`) with typed structs, runtime anonymous struct literals, ZST tags, and `align(16)` payloads and flushes into a superset `World`
- **THEN** all components are applied in emission order, ZST fields push zero payload bytes, and affected `FullOwning` groups pack cleanly

#### Scenario: Commands bundle operations preserve strong OOM atomicity
- **WHEN** `cmds.addBundle(...)` or `cmds.spawnWithBundle(...)` fails with `OutOfMemory` during either `ops` or `payload` capacity reservation
- **THEN** `cmds.ops` and `cmds.payload` remain logically unchanged and `spawnWithBundle` does NOT consume any entity ID from the bound `EntityReserver`
