# world-snapshots Specification

## Purpose

Defines safe-by-default, dense-only `World` snapshot capture and atomic deterministic rollback/restore (`World.Snapshot(options)`), along with sanctioned read-only inspection and validated entity registry loading for external Save/Load serialization.

## Requirements

### Requirement: World.Snapshot comptime configuration and safety validation
`World` SHALL provide `World.Snapshot(options)` returning an unmanaged, unpinned snapshot container with `.empty` and `deinit(allocator)`. By default it SHALL include the entity registry, all `.entity_store`s, and `FullOwning` group sizes while excluding all `.singleton`s. Optional `.singletons` and `.exclude_stores` MUST be validated at compile time against invalid keys, store kinds, duplicates, partial group splits, and `deinit`-declaring singletons.

#### Scenario: Default and valid explicit Snapshot options compile cleanly
- **WHEN** a caller defines `World.Snapshot(.{})` or `World.Snapshot(.{ .singletons = .{ .game_state, .maybe_seed }, .exclude_stores = .{ .cache } })` where opted-in singletons are value types without `deinit` and excluded stores do not partially split any `FullOwning` group
- **THEN** compilation succeeds, `Snap.empty` requires zero heap allocations, `Snap.empty.isCaptured()` is `false`, and `deinit(allocator)` frees all snapshot buffers with zero leaks

#### Scenario: Comptime validation rejects invalid option names, store kinds, duplicates, and group splits
- **WHEN** `World.Snapshot(options)` receives an unknown option key, an unknown store tag, an `.entity_store` in `.singletons`, a `.singleton` in `.exclude_stores`, duplicate tags, or an `.exclude_stores` set that includes some but not all owned fields of a `FullOwning` group
- **THEN** compilation fails with a diagnostic identifying the invalid option, field, or split group

#### Scenario: Comptime validation rejects resource-owning singletons with deinit
- **WHEN** a caller opts a `Singleton(T)` into `.singletons` whose `T` (or optional child `U` in `Singleton(?U)`, or any by-value nested struct/union/array/optional field) declares `deinit` (such as `EventQueue(E)`, `std.ArrayList(T)`, or a custom resource struct)
- **THEN** compilation fails with a diagnostic stating that opted-in snapshot singletons must not declare `deinit`

### Requirement: Dense-only World snapshot capture with zero-allocation steady state
`Snapshot.capture(allocator, world: *const World)` SHALL assert `!world.reservations_active` in runtime-safe builds and copy the entity registry, included `FullOwning` group sizes, opted-in `.singleton` values, and flat dense arrays for included `.entity_store`s with zero sparse pages or ZST payload bytes. Warmed re-capture SHALL allocate zero memory with strong OOM atomicity, and `clearRetainingCapacity()` SHALL reset captured state retaining capacity.

#### Scenario: Capture copies registry, dense stores, group sizes, and opted-in singletons from *const World
- **WHEN** `try snap.capture(allocator, &world)` is called on a populated `*const World` with live/destroyed/recycled entities, grouped and ungrouped components (including ZST tags), and both opted-in and excluded singletons
- **THEN** `snap.isCaptured()` becomes `true`, zero sparse pages are allocated inside `snap`, and `snap` holds the exact dense entity order, component values, entity registry, group sizes, and opted-in singleton values

#### Scenario: Repeated capture into a warmed snapshot allocates zero memory
- **WHEN** a `Snapshot` slot in a rollback ring has already captured a world state with sufficient capacity and `snap.capture(failing_zero_alloc, &world)` is called again with equal or smaller store and registry sizes
- **THEN** `capture` succeeds with zero heap allocations

#### Scenario: Capture maintains strong OOM atomicity on allocation failure
- **WHEN** `snap.capture(allocator, &world)` fails with `error.OutOfMemory` while growing `generations`, `recycled`, or any dense store buffer
- **THEN** `snap` returns `error.OutOfMemory` with its prior `isCaptured()` state and previously captured contents completely unchanged and zero memory leaks

### Requirement: Atomic deterministic World snapshot restore
`Snapshot.restore(world: *World)` SHALL accept `*const Snapshot`, assert `!world.reservations_active` in runtime-safe builds, return `error.EmptySnapshot` if uncaptured, and restore atomically with strong OOM safety. It SHALL reinstate exact registry state, dense store order, included `FullOwning` group sizes with zero drift, and opted-in `.singleton` values; clear `.exclude_stores` and reset fully-excluded groups retaining capacity; and leave non-opted-in `.singleton` stores untouched.

#### Scenario: Rollback restore produces bit-for-bit deterministic re-simulation
- **WHEN** a caller captures a snapshot at tick `T`, advances `World` with spawns, destroys, component updates, `FullOwning` group changes, and singleton mutations, then calls `try snap.restore(&world)` and re-runs the same deterministic ticks
- **THEN** entity IDs, `EntityRef` generations, `recycled` reuse order, `SparseSet` dense ordering, `FullOwning` group prefixes, and opted-in POD singletons match bit-for-bit with zero group drift, while non-opted-in singletons (such as `EventQueue` or network state) remain untouched

#### Scenario: Excluded entity stores and fully-excluded groups are cleared cleanly on restore
- **WHEN** a `World` snapshot excludes an ungrouped `.entity_store` or all stores of a `FullOwning` group via `.exclude_stores`, entries are inserted into those excluded stores after capture, and `try snap.restore(&world)` is called
- **THEN** every excluded `.entity_store` is cleared retaining capacity (`count() == 0`), any fully-excluded `FullOwning` group has `groupSize() == 0` with zero drift, and no out-of-bounds or stale entity IDs remain

#### Scenario: Uncaptured snapshot returns EmptySnapshot while captured empty world restores cleanly
- **WHEN** `try empty_snap.restore(&world)` is called on an uncaptured `Snap.empty`
- **THEN** it returns `error.EmptySnapshot` leaving `world` unchanged; whereas capturing an empty `World` (`next_entity == 0`) and later restoring it clears `world` back to `next_entity == 0` with zero entities

#### Scenario: Restore reuses warm World buffers with zero allocations and preserves strong OOM atomicity
- **WHEN** `snap.restore(&world)` runs on a `World` whose capacity and sparse pages already cover the snapshot
- **THEN** zero heap allocations occur; and if `restore` fails with `error.OutOfMemory` while growing `world`'s registry or store buffers/pages, `world` remains completely unchanged with zero group drift and zero memory leaks

#### Scenario: Snapshot can be restored multiple times
- **WHEN** a caller invokes `try snap.restore(&world)` repeatedly on the same `*const Snapshot` across divergent simulation branches
- **THEN** each restore produces the exact same initial world state without consuming or mutating `snap`

### Requirement: Sanctioned Save/Load entity registry inspection on World
`World` SHALL expose `world.entityRegistry()` on `*const World` returning a read-only `EntityRegistryView` struct (`next_entity: EntityIdType`, `generations: []const GenerationType`, `recycled: []const EntityIdType`) so external serializers can persist exact entity liveness and recycling state without accessing mutable `World` internals.

#### Scenario: Read-only entityRegistry view reflects entity lifecycle state accurately
- **WHEN** entities are created, destroyed, and recycled on a `World` and `const reg = const_world.entityRegistry()` is queried
- **THEN** `reg.next_entity` equals `@intCast(reg.generations.len)`, `reg.generations` exposes the exact even/odd generation table, and `reg.recycled` exposes the exact recycled ID stack

### Requirement: Validated Save/Load entity registry loader on World
`World` SHALL provide `try world.loadEntityRegistry(generations: []const GenerationType, recycled: ?[]const EntityIdType)` asserting `!self.reservations_active` in runtime-safe builds. Before mutating `World`, it MUST validate registry invariants (`error.InvalidEntityRegistry`) and reserve memory (`error.OutOfMemory`) atomically, then clear all `.entity_store`s retaining capacity, reset `FullOwning` groups with zero drift, install the registry, and leave `.singleton`s untouched.

#### Scenario: Validated load with explicit recycled slice preserves EntityRef liveness and LIFO order
- **WHEN** a caller saves `const reg = world.entityRegistry()` and component stores, loads them into a target `World` via `try target.loadEntityRegistry(reg.generations, reg.recycled)` followed by raw `SparseSet` inserts and `target.syncGroups()`
- **THEN** previously persisted live `EntityRef`s remain alive, stale/destroyed `EntityRef`s remain dead, subsequent `createEntity()` calls pop recycled IDs in the exact saved LIFO order, `FullOwning` groups are aligned with zero drift, and existing `.singleton` stores remain untouched

#### Scenario: Validated load with null recycled slice reconstructs recycled stack deterministically
- **WHEN** a caller invokes `try target.loadEntityRegistry(saved_gens, null)` with a `generations` slice containing odd (dead) and even (live) slots
- **THEN** `target.entityRegistry().recycled` is deterministically populated with every odd-generation slot in reverse ID order (so the lowest dead IDs are reused first) and all live/dead `EntityRef` checks match `saved_gens`

#### Scenario: Invalid registry inputs are rejected without mutating World
- **WHEN** `world.loadEntityRegistry(generations, recycled)` is called with an out-of-bounds ID in `recycled` (`id >= generations.len`), an even (live) slot in `recycled`, a duplicate ID in `recycled`, a `recycled` slice missing an odd-generation slot from `generations`, or `generations.len > std.math.maxInt(EntityIdType)`
- **THEN** `loadEntityRegistry` returns `error.InvalidEntityRegistry` and leaves `world`'s existing entities, stores, groups, generations, and recycled stack completely unchanged

#### Scenario: Allocation failure during loadEntityRegistry leaves World unchanged
- **WHEN** `world.loadEntityRegistry(generations, recycled)` fails with `error.OutOfMemory` while reserving capacity for `generations`, `recycled`, or validation scratch memory
- **THEN** `loadEntityRegistry` returns `error.OutOfMemory` and leaves `world`'s existing entities, stores, groups, generations, and recycled stack completely unchanged
