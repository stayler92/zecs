# Spec Delta

## ADDED Requirements

### Requirement: Generational invalidation on bulk entity clear
`World.clearEntities()` SHALL invalidate every previously live entity by transitioning its even generation to odd and recycling its slot rather than resetting `next_entity` to `0`, preserving the even/odd liveness invariant and preventing ABA aliasing of stale `EntityRef`s across scene resets.

#### Scenario: Stale EntityRefs held across clearEntities remain invalid even after new spawns
- **WHEN** an entity `e0` (`gen = 0`) is created, `try world.clearEntities()` is invoked, and a new entity `e_new` is created via `createEntity()`
- **THEN** `world.isAlive(e0)` and `world.ref(e0.id)` return `false` / `null` immediately after `clearEntities()`, `e_new` reuses a recycled slot with an incremented even generation (`gen = 2`), and `world.isAlive(e0)` remains `false` after `e_new` is created

#### Scenario: Already-dead recycled slots are not double-bumped or duplicated by clearEntities
- **WHEN** entities `e0`, `e1`, `e2` are created, `e1` is destroyed via `destroyEntity(e1)` (odd `gen = 1`), and `try world.clearEntities()` is invoked
- **THEN** `e0` and `e2` transition from even `0` to odd `1`, `e1` remains odd `1`, and subsequent `createEntity()` calls issue distinct entity IDs without duplicating `e1.id`
