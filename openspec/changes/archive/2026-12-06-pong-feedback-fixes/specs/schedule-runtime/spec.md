# Spec Delta

## ADDED Requirements

### Requirement: Comptime branch-quota scalability for multi-stage schedules
`Schedule(World, RunCtx, Stages)`, `Schedule.init`, `ConflictGraph`, and `formatPlan()` SHALL compile cleanly for realistic multi-stage, multi-store game worlds (including 6+ stages, 16+ stores, and 12+ systems) without requiring callers to wrap schedule declarations in `@setEvalBranchQuota` or hitting runtime-method comptime branch limits.

#### Scenario: Multi-stage schedule with 6+ stages and 16+ stores compiles without caller quota workarounds
- **WHEN** a consumer declares a `Schedule` with at least 6 stages, 16 stores (including `SparseSet`, `Singleton`, `EventQueue`, and `FullOwning` groups), and 12+ systems, and calls `Schedule.init(allocator)`, `formatPlan()`, `runSingleThreaded`, and `runMultiThreaded` without any `@setEvalBranchQuota` at the call site
- **THEN** compilation succeeds cleanly and all stages execute with zero leaks

## MODIFIED Requirements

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
