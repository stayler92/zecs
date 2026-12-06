# schedule-runtime Specification

## Purpose

Defines the comptime `ConflictGraph` dependency analyzer, multi-stage `Schedule(World, RunCtx, Stages)` with deterministic inter-stage sync points, and encapsulated single-threaded and multi-threaded Task DAG execution backends.

## Requirements

### Requirement: Comptime ConflictGraph dependency analysis
`ConflictGraph` SHALL analyze all systems within a stage at compile time using their declared access descriptors, expanding `FullOwning` groups to their underlying stores and marking exclusive `*World` systems as conflicting with every store, and SHALL construct an acyclic dependency graph respecting system declaration order with redundant transitive edges pruned.

#### Scenario: Disjoint systems have no dependency edge
- **WHEN** a stage declares System A (`Write(Position)`, `Read(Velocity)`) followed by System B (`Write(Health)`, `Read(Velocity)`)
- **THEN** the comptime conflict graph contains no edge between A and B (both read `Velocity` safely and write disjoint stores)

#### Scenario: Read-write and write-write conflicts create declaration-order edges
- **WHEN** a stage declares System A (`Write(Position)`) followed by System B (`Read(Position)`) followed by System C (`Write(Position)`)
- **THEN** the conflict graph contains directed edges `A -> B` and `B -> C`, and prunes the redundant transitive edge `A -> C`

#### Scenario: Group access conflicts with individual store access on owned fields
- **WHEN** a stage declares System A (`Group(.movers, .{ .pos = ecs.Write(Position), .vel = ecs.Read(Velocity) })`) followed by System B (`Read(Position)`) and System C (`Read(Velocity)`)
- **THEN** the conflict graph creates edge `A -> B` (write/read conflict on `.pos`) and creates NO edge between A and C (shared read on `.vel`)

#### Scenario: Exclusive World system forms a full barrier within its stage
- **WHEN** a stage declares System A, ExclusiveSystem (`*World`), and System B
- **THEN** the conflict graph enforces `A -> ExclusiveSystem -> B` so ExclusiveSystem never overlaps with any other system

#### Scenario: Comptime plan inspection reports stage topology
- **WHEN** a caller inspects a schedule's comptime execution plan
- **THEN** the resolved stages, dependency edges, and topological levels are available without running the schedule

### Requirement: Multi-stage Schedule with deterministic inter-stage sync points
`Schedule(World, RunCtx, Stages)` SHALL execute stages sequentially and run a sync point after each stage that commits atomic entity reservations, flushes all per-system `Commands` buffers in strict system declaration order, and merges all per-system `EventWriter` buffers into their corresponding `World` `EventQueue(T)` singletons in strict system declaration order. Concurrent `Commands.spawn()` IDs reflect thread arrival order while flush and merge order stay deterministic.

#### Scenario: Entities spawned in stage 1 are visible and group-packed in stage 2
- **WHEN** Stage 1 contains a spawner emitting `cmd.spawn()` + `cmd.add(e, .pos, ...)` + `cmd.add(e, .vel, ...)` and Stage 2 reads `Group(.movers, .{ .pos = ecs.Read(Position), .vel = ecs.Read(Velocity) })`
- **THEN** the sync point between Stage 1 and Stage 2 flushes the commands and packs `.movers` so Stage 2 observes the newly spawned entity inside the packed group slice

#### Scenario: Parallel EventWriter emissions merge in deterministic declaration order
- **WHEN** Stage 1 runs System A (emitting `[1, 2]`) and System B (emitting `[3, 4]`) concurrently via `EventWriter(u32)`
- **THEN** after the Stage 1 sync point, `World`'s `EventQueue(u32)` contains `[1, 2, 3, 4]` in both single-threaded and multi-threaded runs

#### Scenario: Per-system command and event buffers reuse capacity across runs
- **WHEN** a `Schedule` is executed repeatedly across many ticks and then deinitialized via `deinit()`
- **THEN** per-system staging buffers retain capacity across ticks via `clearRetainingCapacity()` and release all heap memory on `deinit()` with zero leaks

#### Scenario: Parallel Commands.spawn() flushes in declaration order with unique live EntityRefs
- **WHEN** Stage 1 runs two non-conflicting systems concurrently under `runMultiThreaded`, each calling `cmds.spawn()` and adding components
- **THEN** every spawned `EntityRef` is unique and alive after the sync point, and command buffers flush in strict system declaration order (even though the numeric IDs assigned by the lock-free reserver may differ between single-threaded and multi-threaded runs)

### Requirement: Encapsulated single-threaded execution backend
`Schedule.runSingleThreaded(&world, ctx)` SHALL execute every stage's systems sequentially in declaration order using the same comptime `ConflictGraph` contract, with zero thread creation, zero atomic synchronization overhead, and no `std.Io` dependency.

#### Scenario: Single-threaded execution runs cleanly without std.Io
- **WHEN** a caller invokes `try schedule.runSingleThreaded(&world, ctx)` on a schedule with multiple stages, stateful systems, `Commands`, and `EventWriter`s
- **THEN** all systems execute in declaration order, inter-stage sync points flush commands and merge events identically to multi-threaded semantics, and any system error propagates immediately

### Requirement: Encapsulated multi-threaded Task DAG execution backend
`Schedule.runMultiThreaded(&world, ctx, io)` SHALL execute each stage's comptime `ConflictGraph` concurrently over a caller-provided Zig `std.Io` backend using stack-allocated per-stage atomic dependency counters with zero per-tick heap allocations in the dispatcher, enforcing all dependency edges, running `.main_thread` systems exclusively on the calling thread, and propagating the first system error cleanly after all in-flight tasks finish.

#### Scenario: Independent systems execute concurrently while respecting dependency edges
- **WHEN** `schedule.runMultiThreaded(&world, ctx, io)` executes a stage containing independent chains (`A1 -> A2` and `B1 -> B2`) on a multi-threaded `std.Io.Threaded` pool
- **THEN** `A2` can begin as soon as `A1` finishes without waiting for `B1`, all dependency edges hold (`A1` happens-before `A2`, `B1` happens-before `B2`), and the resulting component values match `runSingleThreaded`

#### Scenario: Main-thread-affine systems execute on the calling thread
- **WHEN** a multi-threaded stage includes a system declaring `pub const thread_affinity = .main_thread` alongside `.any_thread` systems
- **THEN** the `.main_thread` system runs on the exact thread that invoked `runMultiThreaded` while `.any_thread` systems execute concurrently on worker threads

#### Scenario: Worker system error drains in-flight tasks before returning
- **WHEN** a system returns an error (such as `error.OutOfMemory` or a custom domain error) during `runMultiThreaded`
- **THEN** all already-dispatched in-flight tasks complete safely before `runMultiThreaded` returns the captured error (preventing dangling stack references) and the failed stage's command flush is aborted cleanly

### Requirement: Platform-agnostic multi-schedule orchestration
Multiple independent `Schedule` types (such as `FixedSim`, `FrameUpdate`, and read-only `Render`) SHALL be instantiable over the same `World` type (or shared `SimStores` subset) and driven directly by the caller/platform loop.

#### Scenario: Fixed simulation schedule and read-only render schedule share one World
- **WHEN** an application drives `FixedSim` via `FixedClock` (single- or multi-threaded) and invokes a separate `RenderSchedule(MyWorld, RenderCtx, ...)` passing `&frame` and `clock.alpha()`
- **THEN** both schedules operate cleanly over the same `World`, `RenderSchedule` compiles with strictly read-only views over simulation stores, and a headless target can compile `FixedSim` without referencing `RenderSchedule`

### Requirement: Comptime branch-quota scalability for multi-stage schedules
`Schedule(World, RunCtx, Stages)`, `Schedule.init`, `ConflictGraph`, and `formatPlan()` SHALL compile cleanly for realistic multi-stage, multi-store game worlds (including 6+ stages, 16+ stores, and 12+ systems) without requiring callers to wrap schedule declarations in `@setEvalBranchQuota` or hitting runtime-method comptime branch limits.

#### Scenario: Multi-stage schedule with 6+ stages and 16+ stores compiles without caller quota workarounds
- **WHEN** a consumer declares a `Schedule` with at least 6 stages, 16 stores (including `SparseSet`, `Singleton`, `EventQueue`, and `FullOwning` groups), and 12+ systems, and calls `Schedule.init(allocator)`, `formatPlan()`, `runSingleThreaded`, and `runMultiThreaded` without any `@setEvalBranchQuota` at the call site
- **THEN** compilation succeeds cleanly and all stages execute with zero leaks
