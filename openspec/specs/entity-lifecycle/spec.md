# Entity Lifecycle Specification

## Purpose

Defines entity identity types (`EntityIdType`, `GenerationType`, `EntityRef`), generational handle validation, entity creation and ID recycling, atomic entity destruction, and raw-ID vs ref-checked component access across `World` and standalone helpers.

**Authoritative sources**: `src/entity/constants.zig`, `src/world.zig`, `docs/02-entity-lifecycle.md`.

## Requirements

### Requirement: Entity Identity Types and Sentinel
The library SHALL define:
- `EntityIdType` as `u32` (dense numeric ID slot used as the key inside stores)
- `GenerationType` as `u32` (per-ID counter incremented on destruction)
- `EntityRef` as a struct `{ id: EntityIdType, gen: GenerationType }` with sentinel `EntityRef.invalid = .{ .id = maxInt(EntityIdType), .gen = maxInt(GenerationType) }` and equality predicate `EntityRef.eql(a, b) bool`.

#### Scenario: EntityRef.invalid never matches a live entity
- **GIVEN** any `World`
- **WHEN** `world.isAlive(EntityRef.invalid)` is called
- **THEN** it returns `false` because `maxInt(EntityIdType)` can never be allocated by `createEntity`

#### Scenario: EntityRef.eql compares both id and generation
- **GIVEN** two `EntityRef` values `a` and `b`
- **WHEN** `EntityRef.eql(a, b)` is evaluated
- **THEN** it returns `true` if and only if `a.id == b.id` and `a.gen == b.gen`

---

### Requirement: Entity Creation and ID Recycling
`World.createEntity(self: *Self) !EntityRef` SHALL allocate entities using the following policy:
1. If `self.recycled` is non-empty, it MUST pop the most recently recycled ID (LIFO) and return `.{ .id = id, .gen = self.generations.items[id] }` without altering `next_entity` or `generations`.
2. If `self.recycled` is empty and `self.next_entity >= std.math.maxInt(EntityIdType)`, it MUST return `error.TooManyEntities`.
3. Otherwise, it MUST assign `id = self.next_entity`, increment `self.next_entity`, append `0` to `self.generations`, invoke `try self.runMemoryPressurePass()` so flat-sparse stores cover the new ID range, and return `.{ .id = id, .gen = 0 }`.

#### Scenario: Fresh entities receive sequential IDs starting at 0 with generation 0
- **GIVEN** a newly initialized `World`
- **WHEN** `createEntity()` is called three times
- **THEN** the returned refs are `{ .id = 0, .gen = 0 }`, `{ .id = 1, .gen = 0 }`, and `{ .id = 2, .gen = 0 }`
- **AND** `runMemoryPressurePass()` has run so `DenseSparseSet` stores can immediately accept inserts for those IDs

#### Scenario: Destroyed entity IDs are recycled with their bumped generation
- **GIVEN** two live entities `e0` (`id = 0, gen = 0`) and `e1` (`id = 1, gen = 0`)
- **WHEN** `try world.destroyEntity(e0)` is called and then `const e2 = try world.createEntity()`
- **THEN** `e2.id == 0`
- **AND** `e2.gen == 1` (`e2.gen != e0.gen`)

---

### Requirement: Atomic Idempotent Entity Destruction
`World.destroyEntity(self: *Self, ref: EntityRef) !void` SHALL:
1. Return immediately as a no-op if `!self.isAlive(ref)`.
2. Eagerly remove `ref.id` from every store in `self.stores` that declares `remove` via `self.clearEntityComponents(ref.id)`.
3. Increment `self.generations.items[ref.id]` using wrapping addition (`+%= 1`).
4. Push `ref.id` onto `self.recycled`.

#### Scenario: Destroying a live entity clears components and invalidates stale handles
- **GIVEN** a live entity `e` with components in `health` and `speed`
- **WHEN** `try world.destroyEntity(e)` is called
- **THEN** `world.stores.health.has(e.id)` and `world.stores.speed.has(e.id)` are both `false`
- **AND** `world.isAlive(e)` is `false`
- **AND** `world.getComponent(e, &world.stores.health)` returns `null`

#### Scenario: Double-destroying an entity is an idempotent no-op
- **GIVEN** a destroyed entity handle `e`
- **WHEN** `try world.destroyEntity(e)` is called a second time
- **THEN** it succeeds without panicking, without bumping generation a second time, and without pushing `e.id` onto `recycled` twice

#### Scenario: Recycled entity does not inherit prior components
- **GIVEN** an entity `e0` that had `health = 100`, was destroyed, and whose ID was recycled into `e1`
- **WHEN** looking up `health` for `e0` and `e1` via `world.getComponent`
- **THEN** both `world.getComponent(e0, &world.stores.health)` and `world.getComponent(e1, &world.stores.health)` return `null`

---

### Requirement: Generation-Checked Liveness and Component Lookup
`World` and the module-level helpers (`ecs.isAlive`, `ecs.getComponent`) SHALL enforce generation validation at the handle boundary while keeping stores keyed strictly by raw `EntityIdType`:
- `isAlive`: returns `false` if `ref.id >= generations.items.len`, else `generations.items[ref.id] == ref.gen`.
- `world.deref(ref)`: returns `ref.id` if `world.isAlive(ref)`, else `null`.
- `world.getComponent(ref, store)`: returns `null` if `!world.isAlive(ref)`, else `store.get(ref.id)` (preserving the concrete return type `@TypeOf(store.get(ref.id))`).
- `ecs.getComponent(T, generations, ref, store: ComponentStore(T))`: returns `null` if `!ecs.isAlive(generations, ref)`, else `store.get(ref.id)`.

#### Scenario: Out-of-range entity ID is never alive
- **GIVEN** a `World` with fewer than 999 created entities
- **WHEN** `world.isAlive(.{ .id = 999, .gen = 0 })` is called
- **THEN** it returns `false` without out-of-bounds indexing

#### Scenario: Standalone helpers allow systems to validate refs without holding a World pointer
- **GIVEN** a system holding `*const std.ArrayListUnmanaged(GenerationType)` and a `ComponentStore(T)`
- **WHEN** the system calls `ecs.isAlive(generations, ref)` or `ecs.getComponent(T, generations, ref, store)`
- **THEN** it observes the exact same liveness and stale-ref rejection semantics as `World.isAlive` and `World.getComponent`

---

### Requirement: Raw-ID Component Mutation and Sweep Helpers
`World` SHALL expose raw-ID convenience helpers:
- `addComponent(self, id, store, value) !void` delegating to `try store.insert(id, value)`
- `removeComponent(self, id, store) void` delegating to `_ = store.remove(id)`
- `clearEntityComponents(self, id) void` invoking `_ = store.remove(id)` on every field in `self.stores` whose type declares `remove` (skipping stores without `remove`, such as `SingletonStore`, `CommandQueues`, and `InputState`, at comptime).

#### Scenario: clearEntityComponents strips all per-entity stores while skipping non-entity stores
- **GIVEN** a `World` whose `Stores` includes `SparseSet` fields alongside `SingletonStore`, `CommandQueues`, and `InputState`
- **WHEN** `world.clearEntityComponents(e.id)` is called
- **THEN** `e.id` is removed from every store declaring `remove`
- **AND** non-entity stores are untouched and skipped at comptime

## Traceability & Notes

- **Exports**: `EntityIdType`, `GenerationType`, `EntityRef`, `isAlive`, `getComponent` (`src/root.zig:12-16`, `src/entity/constants.zig:5-39`).
- **World methods**: `createEntity`, `destroyEntity`, `isAlive`, `deref`, `getComponent`, `addComponent`, `removeComponent`, `clearEntityComponents` (`src/world.zig:269-365`).
- **Unit tests**: `src/world.zig` lines `483-608`.
- **Wrap note**: `generations.items[ref.id] +%= 1` wraps silently at `2^32` destroys on a single ID slot (explicitly noted in `src/world.zig:289-292`).
