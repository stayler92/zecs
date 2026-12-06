# Spec Delta

## Purpose

Defines compiler-enforced typed system parameter views (`Read`, `Write`, `Query`, `QueryExclude`, `Group`, `EventReader`, `EventWriter`, `*Commands(SubsetStores)`, `*World`, `RunCtx`), stateful/stateless system conventions, intra-system aliasing validation, and thread-affinity declarations.

## ADDED Requirements

### Requirement: Entity store Read and Write views with value-only safety
`Read(T)` and `Write(T)` (plus field-tag variants `ReadField(.tag, T)` and `WriteField(.tag, T)`) SHALL provide concrete read-only and value-mutable views over `SparseSet(T)` while omitting structural mutation methods (`insert`, `remove`, `clearRetainingCapacity`, `clearAndFree`).

#### Scenario: Write(T) permits in-place component value mutation without exposing structural ops
- **WHEN** a system declares `pos: ecs.Write(Position)` and iterates `pos.valuesMut()` to update coordinates
- **THEN** component values update in place, while structural methods such as `insert` and `remove` are not present on `Write(Position)`

#### Scenario: Read(T) prevents mutation at compile time
- **WHEN** a system declares `vel: ecs.Read(Velocity)`
- **THEN** `vel.get(id)` returns `?*const Velocity`, `vel.values()` returns `[]const Velocity`, and mutable accessors are absent

#### Scenario: Explicit field-tag views disambiguate duplicate component types
- **WHEN** a `World` declares two stores with the same `Elem` type (e.g. `pos: SparseSet(Vec2)` and `prev_pos: SparseSet(Vec2)`) and a system requests `WriteField(.pos, Vec2)` and `ReadField(.prev_pos, Vec2)`
- **THEN** each view binds to its named store field without ambiguity, whereas `Read(Vec2)` alone fails compilation with an ambiguity error

### Requirement: Singleton ReadSingleton and WriteSingleton views
`ReadSingleton(T)` and `WriteSingleton(T)` (plus field-tag variants `ReadSingletonField(.tag, T)` and `WriteSingletonField(.tag, T)`) SHALL provide concrete read-only and mutable views over `Singleton(T)`.

#### Scenario: ReadSingleton and WriteSingleton bind cleanly to World singletons
- **WHEN** a `World` defines `score: Singleton(Score)` and a system requests `ReadSingleton(Score)` or `WriteSingleton(Score)`
- **THEN** `ReadSingleton(Score).get()` returns `*const Score` and `WriteSingleton(Score)` allows `getMut()` and `set()` against `world.stores.score`

### Requirement: Typed Query and QueryExclude system views
`Query(AccessTuple)` and `QueryExclude(AccessTuple, ExcludeTypes)` SHALL let a system iterate entities matching all included components (and lacking excluded components) with per-component `Read`/`Write` constness enforced on yielded pointers.

#### Scenario: Query yields mutable pointers for Write and const pointers for Read
- **WHEN** a system declares `q: ecs.Query(.{ ecs.Write(Position), ecs.Read(Velocity) })` and iterates `while (q.next()) |row|`
- **THEN** `row.c0` has type `*Position`, `row.c1` has type `*const Velocity`, and excluded components declared in `QueryExclude` filter out matching entities without granting write access

### Requirement: Typed Group view with per-field access constness
`Group(group_tag, access_spec)` SHALL be a standalone concrete view type declaring per-field `Read(T)` / `Write(T)` access (e.g. `ecs.Group(.movers, .{ .pos = ecs.Write(Position), .vel = ecs.Read(Velocity) })`) and SHALL expose aligned dense slices of the named `FullOwning` group with `[]const T` for read fields, `[]T` for write fields, and immutable `entities: []const EntityIdType`.

#### Scenario: Group view grants mutable and const slices per field specification
- **WHEN** a system declares `movers: ecs.Group(.movers, .{ .pos = ecs.Write(Position), .vel = ecs.Read(Velocity) })` and calls `const g = movers.slice()`
- **THEN** `g.pos` has type `[]Position`, `g.vel` has type `[]const Velocity`, `g.entities` has type `[]const EntityIdType`, and all slice lengths equal the group's packed prefix size

#### Scenario: Group view referencing an unknown group, unowned field, or mismatched type fails at compile time
- **WHEN** a system declares `ecs.Group(.unknown, ...)`, lists a field not owned by that group, or specifies a mismatched component type for a field
- **THEN** compilation fails with a clear compile-time diagnostic

### Requirement: Parallel-safe EventReader and EventWriter system views
`EventReader(T)` SHALL expose read-only slice access (`items() []const T`, `len()`, `isEmpty()`) over a `World` `Singleton(EventQueue(T))`, and `EventWriter(T)` SHALL append emitted events into a per-system staging buffer that does not conflict with other `EventWriter(T)` systems in the same stage.

#### Scenario: Multiple systems concurrently emit events via EventWriter(T)
- **WHEN** two systems in the same stage both declare `audio: ecs.EventWriter(PlaySound)` and emit events during execution
- **THEN** neither system conflicts with the other in the schedule conflict graph, and at the stage sync point all emitted events are merged into `World`'s `Singleton(EventQueue(PlaySound))` in deterministic system declaration order

#### Scenario: EventReader(T) sees events already present in the World queue
- **WHEN** a system in a subsequent stage declares `audio: ecs.EventReader(PlaySound)`
- **THEN** `audio.items()` contains all events merged before that stage began

### Requirement: Stateless, stateful, contextual, exclusive, and main-thread-affine systems
Systems registered in a `Schedule` SHALL support stateless `pub fn run(...)`, stateful `pub fn run(self: *@This(), ...)` (with optional `init` and `deinit` hooks), optional `RunCtx` parameter, `*Commands(SubsetStores)` deferred structural commands, exclusive `*World` access, optional error return (`void` or `!void`), and optional `pub const thread_affinity: ThreadAffinity = .main_thread`.

#### Scenario: Stateful system initializes, persists state across runs, and deinitializes cleanly
- **WHEN** a system struct declares internal state fields with `init(allocator)` and `deinit(allocator)` and runs across multiple schedule invocations
- **THEN** `Schedule.init` initializes the system, state persists across invocations, and `Schedule.deinit` cleans it up with zero leaks

#### Scenario: System omitting RunCtx compiles alongside systems accepting RunCtx
- **WHEN** a `Schedule(MyWorld, SimCtx, ...)` contains one system taking `ctx: SimCtx` and another system taking no context parameter
- **THEN** both systems compile and execute cleanly within the same schedule

#### Scenario: Exclusive system receives mutable World directly
- **WHEN** a system declares `world: *MyWorld` in `run`
- **THEN** the system can perform immediate structural `World` operations (`createEntity`, `addComponent`, `destroyEntity`) and is serialized exclusively against all other systems in its stage

### Requirement: Compile-time intra-system aliasing and missing-store validation
`Schedule` SHALL inspect every system's parameter list at compile time and reject missing stores, incompatible `Commands(SubsetStores)`, duplicate mutable borrows of the same store within a single system (including overlap between `Write(T)`/`Read(T)` and `Group` or `Query` or `*World`), and unrecognized parameter types.

#### Scenario: Requesting Write(Position) and Read(Position) in the same system fails at compile time
- **WHEN** a single system declares both `a: ecs.Write(Position)` and `b: ecs.Read(Position)` (or `ecs.Write(Position)` alongside `ecs.Group(.movers, .{ .pos = ecs.Read(Position) })`)
- **THEN** compilation fails with a diagnostic identifying the aliased store conflict

#### Scenario: Requesting a component not registered in World fails at compile time
- **WHEN** a system declares `ecs.Read(UnregisteredComponent)` in a schedule over a `World` lacking `SparseSet(UnregisteredComponent)` or `Singleton(UnregisteredComponent)`
- **THEN** compilation fails with a clear compile-time error naming `UnregisteredComponent`
