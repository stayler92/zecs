# event-and-clock Specification

## Purpose

Defines platform-agnostic generic event transport (`EventQueue(T)`) and fixed-timestep clock accumulation (`FixedClock`) primitives for consistent cross-platform input, simulation, audio, networking, and rendering workflows.

## Requirements

### Requirement: Generic multi-reader EventQueue(T) container
`EventQueue(T)` SHALL be an unmanaged generic event queue compatible with `Singleton(EventQueue(T))` that allows appending events, non-destructive multi-reader iteration over all queued events via `items() []const T`, and capacity-retaining reset via `clearRetainingCapacity()`.

#### Scenario: Multiple readers observe all queued events without stealing
- **WHEN** a producer pushes events `[e1, e2]` into `EventQueue(T)` and two independent consumers read `queue.items()`
- **THEN** both consumers observe `[e1, e2]` in insertion order and `queue.len()` remains `2` until explicitly cleared

#### Scenario: EventQueue integrates seamlessly with Singleton and World lifecycle
- **WHEN** a `World` declares `damage: Singleton(EventQueue(DamageEvent))` and events are pushed, read, cleared, and the `World` is deinitialized
- **THEN** `EventQueue(T)` initializes with zero allocations via `.empty`, retains heap capacity across `clearRetainingCapacity()`, and frees all memory during `world.deinit()` with zero leaks

#### Scenario: Appending a batch preserves deterministic order
- **WHEN** a caller calls `appendSlice(allocator, batch)` on `EventQueue(T)`
- **THEN** all items in `batch` are appended in order after existing items and `clearAndFree(allocator)` releases all backing memory

### Requirement: Double-buffered frame-safe event swap on EventQueue(T)
`EventQueue(T)` SHALL support explicit read/write double-buffering (or staged drain via `swap()` / `drain()` semantics) or clean consumer-controlled clearing so fixed-step schedules do not lose edge events on zero-step frames or double-consume them on multi-step frames.

#### Scenario: Unconsumed events persist across zero-step frames until drained
- **WHEN** a platform pushes input events into `EventQueue(RawInput)` and `FixedClock` yields `0` fixed simulation steps for that frame
- **THEN** the events remain available in `EventQueue(RawInput)` until a simulation step drains or clears them

#### Scenario: Events cleared at tick boundary are not re-read on a second step in the same frame
- **WHEN** `FixedClock` yields `2` fixed simulation steps in one frame and step 1 consumes and clears `EventQueue(RawInput)`
- **THEN** step 1 observes the pushed events and step 2 observes an empty queue

### Requirement: FixedClock deterministic fixed-timestep accumulator
`FixedClock` SHALL accumulate real frame delta time, clamp accumulated time to a configurable maximum debt to prevent spiral-of-death stalls, yield fixed `step_dt` steps via a drain loop, and compute the normalized interpolation factor `alpha()` in `[0.0, 1.0)` for rendering.

#### Scenario: Small frame delta accumulates without stepping and yields interpolation alpha
- **WHEN** a `FixedClock` with `step_dt = 0.016` receives `accumulate(0.008)`
- **THEN** `step()` returns `false` (`0` steps taken) and `alpha()` returns approximately `0.5`

#### Scenario: Large frame delta drains exact fixed steps and carries remainder
- **WHEN** a `FixedClock` with `step_dt = 0.016` and `max_steps = 5` receives `accumulate(0.040)`
- **THEN** `step()` returns `true` twice (draining `0.032`), leaves `0.008` in the accumulator, and `alpha()` returns approximately `0.5`

#### Scenario: Excessive frame delta clamps to maximum debt and reports dropped time
- **WHEN** a `FixedClock` with `step_dt = 0.016` and `max_steps = 5` receives `accumulate(2.0)`
- **THEN** accumulated time is clamped to `5 * 0.016 = 0.080`, `step()` fires exactly `5` times, `alpha()` returns `0.0`, and the clamped/dropped time is observable

#### Scenario: Negative or non-positive delta is ignored safely
- **WHEN** `accumulate(dt)` is called with `dt <= 0`
- **THEN** the accumulator does not become negative and `step()` yields `0` steps

### Requirement: Platform-agnostic core boundary
`zecs` core exports SHALL NOT bundle hardcoded platform device schemas (such as desktop `InputState` / `Key` / `MouseButton`) or duck-typed `World` tick/ring-buffer hooks (`CommandQueues`, `clearTickScoped`, `advanceRingBuffers`).

#### Scenario: Core root module exports generic mechanics without hardcoded device schemas
- **WHEN** a consumer imports `@import("ecs")`
- **THEN** `World`, `Empty`, `MergeStructs`, `SparseSet`, `Singleton`, `FullOwning`, `Commands`, `EventQueue`, and `FixedClock` are exported, while legacy `WorldWith*`, `GroupHook`, `CommandQueues`, and `InputState` are absent
