# Spec Delta

## ADDED Requirements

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
