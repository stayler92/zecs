# entity-liveness Specification

## Purpose

Defines the even/odd generational entity liveness contract across `World` and `EntityReserver`, `World.ref(id)` handle resolution, the read-only `Entities` schedule system view, the removal of `Query` and `QueryExclude` iterators in favor of direct `Read`/`Write` and `Group` iteration, and the standalone `join` / `joinExclude` multi-store iterator utilities.

## Requirements

### Requirement: Even/odd generational liveness invariant
Entity generations SHALL encode liveness in their least significant bit: live entities MUST carry even generations (`0, 2, 4, ...`) and destroyed or recycled slots MUST carry odd generations (`1, 3, 5, ...`).

#### Scenario: Creating, destroying, and recreating an entity transitions even to odd to even
- **WHEN** an entity is created via `createEntity()`, destroyed via `destroyEntity(ref)`, and its recycled slot is reallocated by a subsequent `createEntity()`
- **THEN** the initial entity has even generation `0`, destroying it marks the slot dead with odd generation `1` (`isAlive(ref) == false`), and the recreated entity receives even generation `2` with `isAlive` returning `true` only for generation `2`

#### Scenario: Forged odd generation handles are never considered alive
- **WHEN** `isAlive` or `deref` is called with an `EntityRef` carrying an odd generation (including `EntityRef.invalid` or the current odd generation of a destroyed slot)
- **THEN** `isAlive` returns `false` and `deref` returns `null`

### Requirement: Consistent pre-commit liveness for atomic entity reservations
`EntityReserver` SHALL issue even future generations for recycled slots without mutating `World.generations` during an open reservation window, and `commitReservations()` SHALL atomically transition reserved recycled slots to even generations and append even generation `0` for fresh IDs only after fallible growth succeeds.

#### Scenario: Both fresh and recycled uncommitted reservations report not alive until commit
- **WHEN** `World` has at least one recycled slot and a caller reserves both a recycled slot (`r_recycled`) and a fresh slot (`r_fresh`) via `reserveEntity()` or `Commands.spawn()` before calling `commitReservations()`
- **THEN** both `world.isAlive(r_recycled)` and `world.isAlive(r_fresh)` return `false` before `commitReservations()`, and both return `true` with even generations after `commitReservations()` completes

#### Scenario: Failed reservation commit leaves existing generations and recycled slots intact
- **WHEN** `commitReservations()` encounters an allocation failure while extending `generations` for fresh IDs
- **THEN** existing `generations` entries and `recycled` entries remain unchanged

### Requirement: Safe entity ID to EntityRef resolution on World
`World` SHALL provide `world.ref(id) -> ?EntityRef` to resolve a raw `EntityIdType` into its live generational `EntityRef`, returning `null` for dead, recycled, or out-of-bounds IDs.

#### Scenario: world.ref resolves live IDs and rejects dead or out-of-bounds IDs
- **WHEN** an entity `e0` is created, then another entity `e1` is created and destroyed, and `world.ref` is queried for `e0.id`, `e1.id`, and an unallocated ID `999`
- **THEN** `world.ref(e0.id)` returns `e0`, while `world.ref(e1.id)` and `world.ref(999)` both return `null`

### Requirement: Read-only Entities view for Schedule systems
`Entities` SHALL be a concrete, World-independent read-only schedule parameter view providing `isAlive(ref) -> bool`, `deref(ref) -> ?EntityIdType`, and `ref(id) -> ?EntityRef` over `World`'s entity generations without exposing mutation methods.

#### Scenario: Scheduled system destroys queried entities using Entities and Commands
- **WHEN** a scheduled system declares `entities: ecs.Entities`, `health: ecs.Read(Health)`, and `cmds: *ecs.Commands(ecs.Empty)`, iterates `health.entities()` and `health.values()`, and calls `try cmds.destroy(entities.ref(eid).?)` for entities with `hp <= 0`
- **THEN** `entities.ref(eid)` resolves each live entity's `EntityRef`, and after the stage sync point the targeted entities are destroyed

#### Scenario: Scheduled system safely dereferences stored EntityRef targets
- **WHEN** a system declares `entities: ecs.Entities`, `targets: ecs.Read(Target)`, and `positions: ecs.Read(Position)` and calls `entities.deref(target.ref)` before `positions.get(id)`
- **THEN** live targets resolve to their `EntityIdType` and return their position, while destroyed or recycled targets return `null` from `deref` and never read a recycled entity's component

#### Scenario: Entities view adds zero non-exclusive conflict edges and preserves read-only schedules
- **WHEN** a stage declares multiple systems using `ecs.Entities` alongside `Read`, `Write`, `Group`, `Commands`, and `EventWriter` systems, or when a read-only `RenderSchedule` declares `ecs.Entities`
- **THEN** `ConflictGraph` adds zero conflict edges from `Entities` against non-exclusive systems, exclusive `*World` systems still serialize against `Entities` systems, and `RenderSchedule.is_read_only` remains `true`

#### Scenario: Entities view rejects intra-system combination with exclusive World
- **WHEN** a single system declares both `world: *MyWorld` and `entities: ecs.Entities`
- **THEN** compilation fails with an aliasing conflict diagnostic

### Requirement: Removal of standalone and schedule Query abstractions
`zecs` SHALL NOT export standalone `query`, `queryExclude`, or `makeQueries` helpers, nor `Schedule` `Query` or `QueryExclude` parameter views; systems SHALL iterate directly over `Read`/`Write` views and `Group` views.

#### Scenario: Query and QueryExclude exports are absent from root API
- **WHEN** the root module exports are inspected at compile time
- **THEN** `Entities` is exported, and `query`, `queryExclude`, `makeQueries`, `Query`, and `QueryExclude` are not declared on the root module

#### Scenario: Direct Read/Write iteration replaces Query in examples and schedules
- **WHEN** a render system declares `pos: ecs.Read(Position)` and `sprite: ecs.Read(Sprite)` and iterates `sprite.entities()` and `sprite.values()` with `pos.get(eid)`
- **THEN** the schedule compiles as `is_read_only == true` and produces identical output without any `Query` wrapper

### Requirement: Generational invalidation on bulk entity clear
`World.clearEntities()` SHALL invalidate every previously live entity by transitioning its even generation to odd and recycling its slot rather than resetting `next_entity` to `0`, preserving the even/odd liveness invariant and preventing ABA aliasing of stale `EntityRef`s across scene resets.

#### Scenario: Stale EntityRefs held across clearEntities remain invalid even after new spawns
- **WHEN** an entity `e0` (`gen = 0`) is created, `try world.clearEntities()` is invoked, and a new entity `e_new` is created via `createEntity()`
- **THEN** `world.isAlive(e0)` and `world.ref(e0.id)` return `false` / `null` immediately after `clearEntities()`, `e_new` reuses a recycled slot with an incremented even generation (`gen = 2`), and `world.isAlive(e0)` remains `false` after `e_new` is created

#### Scenario: Already-dead recycled slots are not double-bumped or duplicated by clearEntities
- **WHEN** entities `e0`, `e1`, `e2` are created, `e1` is destroyed via `destroyEntity(e1)` (odd `gen = 1`), and `try world.clearEntities()` is invoked
- **THEN** `e0` and `e2` transition from even `0` to odd `1`, `e1` remains odd `1`, and subsequent `createEntity()` calls issue distinct entity IDs without duplicating `e1.id`

### Requirement: Standalone join and joinExclude multi-store iterators
`zecs` SHALL provide standalone `join(includes)` and `joinExclude(includes, excludes)` multi-store intersection iterators (backed by `JoinIterator`) over existing `Read`/`Write`/`ReadField`/`WriteField` views and `*SparseSet`/`*const SparseSet` pointers as a pure local utility requiring zero `Schedule` or `ConflictGraph` changes, while keeping `Query` and `QueryExclude` absent.

#### Scenario: Multi-store join dynamically drives from the smallest store and preserves mutability
- **WHEN** a caller constructs `join(.{ .pos = write_pos, .vel = read_vel, .hp = &hp_set })` over stores with differing cardinalities
- **THEN** `JoinIterator` selects the smallest included store as its driver (indexing its dense values directly without a redundant sparse lookup), yields `Entry` values with `entity: EntityIdType`, mutable `*Elem` fields for `Write`/`WriteField`/`*SparseSet`, and read-only `*const Elem` fields for `Read`/`ReadField`/`*const SparseSet`, and immediately returns `null` when any included store is empty

#### Scenario: joinExclude skips entities present in exclusion stores including zero-sized tags
- **WHEN** a caller invokes `joinExclude(.{ .pos = pos, .vel = vel }, .{ frozen, &dead_set })`
- **THEN** entities present in any excluded store are skipped, while an empty exclusion tuple `.{}` yields the same intersection as `join`

#### Scenario: Scheduled systems use join and joinExclude without Schedule or ConflictGraph changes
- **WHEN** a simulation system in `Schedule` and a read-only system in a `RenderSchedule` (`is_read_only == true`) declare standard `Read`/`Write`/`ReadField`/`WriteField` parameters and iterate via `join` or `joinExclude`
- **THEN** both schedules compile and execute with zero changes to `Schedule` or `ConflictGraph`, `RenderSchedule.is_read_only` remains `true`, and `Query` / `QueryExclude` remain absent from the public API
