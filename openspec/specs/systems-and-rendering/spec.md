# Systems and Rendering Specification

## Purpose

Defines the simulation `System` contract, the `Render system` contract and platform separation boundary, the `ThrottledSystem` / `ThrottledSystemN` fixed-step accumulator wrappers, and Debug-only `Metrics` instrumentation.

**Authoritative sources**: `src/world.zig`, `src/system/throttled_system.zig`, `src/shared/metrics.zig`, `src/shared/helpers.zig`, `src/system/render_system.zig` (draft/unexported), `examples/render_observer.zig`, `docs/03-systems.md`.

## Requirements

### Requirement: Simulation System Contract and Causality
A simulation `System` SHALL be a concrete struct placed as a field on a `World`'s `Systems` struct, with:
- Optional `pub fn init(self: *@This(), world: anytype) void` — called during `World.init` to bind store views (`FullOwningGroup`, `ComponentStore(T)`, or concrete pointers for singletons, `CommandQueues`, `InputState`, and `World.generations`).
- Required `pub fn update(self: *@This(), dt: f32) void` — called by `World.tick(dt)` in `Systems` field declaration order.
- Default field values (or `= undefined` for fields populated in `init`) so `World.init` can default-construct the struct via `.{}`.

There SHALL be no system vtable or dynamic scheduler; `Systems` field declaration order is the sole causality guarantee.

#### Scenario: System binds ComponentStore or FullOwningGroup in init and mutates stores in update
- **GIVEN** a `MoveSystem` with `pos: ComponentStore(Position) = undefined` (or `movers: FullOwningGroup(Stores, Groups, .movers) = undefined`)
- **WHEN** `world.init(allocator)` runs followed by `try world.tick(0.5)`
- **THEN** `MoveSystem.init(&world)` binds the live store view
- **AND** `MoveSystem.update(0.5)` updates component values visible after `tick`

---

### Requirement: Render System Contract and Orchestrator Separation
A `Render system` SHALL be a concrete struct placed as a field on a `World`'s `RenderSystems` struct (separate from `Systems`), with:
- Optional `pub fn init(self: *@This(), world: anytype) void` — called during `World.init` after group hooks and simulation systems have bound.
- Required `pub fn render(self: *@This(), frame: anytype, alpha: f32) void` — called by `World.render(frame, alpha)` in `RenderSystems` field declaration order (draw order).

`World.tick` MUST NOT invoke render systems. Render systems MUST receive the caller-supplied `frame` (`anytype`) and interpolation factor `alpha` (`0` = previous sample, `1` = current sample) without coupling `World` or render systems to platform lifecycle methods (`beginFrame` / `present`).

#### Scenario: Render system interpolates RingBufferedSparseSet slices using alpha
- **GIVEN** a `WorldWithRender` containing `pos: RingBufferedSparseSet(Position, 2)` with initial position `(0, 1)` updated to `(5, 1)` during `world.tick(0.5)`
- **WHEN** the orchestrator creates `frame = platform.beginFrame()`, calls `world.render(&frame, 0.5)`, calls `platform.present()`, and then calls `world.advanceRingBuffers()`
- **THEN** the render system blends `previousSlice()` `(0, 1)` toward `currentSlice()` `(5, 1)` at `alpha = 0.5`, drawing at `(2.5, 1)`
- **AND** `World` never references `Platform`, `beginFrame`, or `present`

#### Scenario: Render system binds a FullOwningGroup view
- **GIVEN** a `WorldWithGroupsAndRender` with `movers: FullOwning(.{ .pos, .vel })` and a render system binding `world.groupView(.movers)` in `init`
- **WHEN** entities are inserted into `pos` and `vel` and `world.render(&frame, 1.0)` is called
- **THEN** the render system reads the live packed prefix size and slices via `view.size()` / `view.groupSlice()`

---

### Requirement: ThrottledSystem and ThrottledSystemN Fixed-Step Wrappers
`ThrottledSystem(comptime T: type, comptime interval: f32) type` (default `max_debt_multiplier = 5`) and `ThrottledSystemN(comptime T: type, comptime interval: f32, comptime max_debt_multiplier: u32) type` SHALL wrap any simulation system `T` exposing:
- `.inner: T = .{}`
- `pub fn init(self: *@This(), world: anytype) void` forwarding to `self.inner.init(world)` if and only if `@hasDecl(T, "init")`
- `pub fn update(self: *@This(), dt: f32) void`

Comptime validation: `interval < 0.0` MUST fail compilation with `@compileError("ThrottledSystem: interval must be >= 0")`.

#### Scenario: Zero interval compiles as an always-tick sentinel
- **GIVEN** `ThrottledSystem(CountSystem, 0.0)`
- **WHEN** `update(0.016)` is called three times
- **THEN** no `accumulator` field exists on the wrapper
- **AND** `inner.update(0.016)` is called every tick with the real `dt` passed through unchanged

#### Scenario: Positive interval fires immediately on first update then drains fixed steps
- **GIVEN** `ThrottledSystem(CountSystem, 1.0)` whose `accumulator` starts initialized to `interval` (`1.0`)
- **WHEN** `update(0.1)` is called
- **THEN** `accumulator` becomes `1.1`, `inner.update(1.0)` fires once passing `interval` as `dt`, and remainder `0.1` is retained
- **WHEN** `update(0.8)` is called next (`0.9 < 1.0`)
- **THEN** `inner.update` does not fire
- **WHEN** `update(0.2)` is called next (`1.1 >= 1.0`)
- **THEN** `inner.update(1.0)` fires once and remainder `0.1` carries forward

#### Scenario: Multi-step drain and debt clamping prevent spiral of death
- **GIVEN** `ThrottledSystem(CountSystem, 1.0)` (default `max_debt = 5 * 1.0 = 5.0`)
- **WHEN** `update(2.9)` is called on a fresh wrapper (`1.0 + 2.9 = 3.9`)
- **THEN** `inner.update(1.0)` fires `3` times leaving `accumulator ≈ 0.9`
- **WHEN** `update(100.0)` is called on a fresh wrapper (`1.0 + 100.0 = 101.0 > 5.0`)
- **THEN** `accumulator` is clamped to `5.0`, `inner.update(1.0)` fires exactly `5` times, and remaining `accumulator ≈ 0.0`
- **AND** `ThrottledSystemN(CountSystem, 1.0, 2)` clamps `max_debt` to `2.0` and fires at most `2` times

#### Scenario: Init forwarding supports systems with or without init
- **GIVEN** `InitSystem` (declares `init`) and `CountSystem` (omits `init`)
- **WHEN** wrapped in `ThrottledSystem` (with `interval == 0.0` or `interval > 0.0`) and placed in a `World`
- **THEN** `World.init` calls wrapper `init`, which forwards to `InitSystem.init` and compiles cleanly as a no-op for `CountSystem`

---

### Requirement: Debug-Only ThrottledSystem Metrics
`Metrics` (`src/shared/metrics.zig`) SHALL provide fields `fire_count: u64 = 0`, `tick_count: u64 = 0`, `debt_dropped: f32 = 0.0`, `update_ns: f64 = 0.0`, and `pub fn reset(self: *@This()) void`.

On `ThrottledSystemCore`:
- When `builtin.mode == .Debug`, `.metrics` SHALL have type `Metrics` and record:
  - `tick_count += 1` per outer `update` call
  - `fire_count += 1` per `inner.update` invocation
  - `debt_dropped += self.accumulator - max_debt` whenever clamping occurs
  - `update_ns`: wall-clock elapsed nanoseconds via `nanoTimestamp()` smoothed by an exponential moving average (`elapsed` on first sample, else `0.05 * elapsed + 0.95 * update_ns`)
- When `builtin.mode != .Debug`, `.metrics` SHALL compile to `void` (`@sizeOf == 0`) with zero timing overhead.

#### Scenario: Debug metrics track ticks, fires, dropped debt, and reset cleanly
- **GIVEN** a Debug build and `var s = ThrottledSystem(CountSystem, 1.0){}`
- **WHEN** `s.update(100.0)` executes (`1.0 + 100.0 = 101.0`, clamped to `5.0`)
- **THEN** `s.metrics.tick_count == 1`, `s.metrics.fire_count == 5`, and `s.metrics.debt_dropped ≈ 96.0`
- **WHEN** `s.metrics.reset()` is called
- **THEN** `tick_count`, `fire_count`, `debt_dropped`, and `update_ns` are all zeroed

#### Scenario: Release builds erase Metrics to zero bytes
- **GIVEN** a non-Debug build (`ReleaseSafe`, `ReleaseFast`, or `ReleaseSmall`)
- **WHEN** inspecting `@TypeOf(throttled_system.metrics)`
- **THEN** its type is `void` and `@sizeOf` is `0`

## Traceability & Notes

- **Exports**: `ThrottledSystem`, `ThrottledSystemN`, `Metrics` (`src/root.zig:47-49`).
- **Implementation**: `src/world.zig:242-263`, `src/system/throttled_system.zig:25-101`, `src/shared/metrics.zig:5-18`, `src/shared/helpers.zig:3-8`.
- **Examples**: `examples/render_observer.zig`.
- **Unit tests**: `src/system/throttled_system.zig:132-292`, `src/world.zig:1177-1331`.

### Audit Notes — Uncommitted Working-Tree Discrepancies (Not Modified)
1. **`src/shared/helpers.zig:3`**: `fn nanoTimestamp() i128` is missing `pub`, causing a compile error when `src/system/throttled_system.zig:4` imports `@import("../shared/helpers.zig").nanoTimestamp`.
2. **`src/system/throttled_system.zig:3`**: `const Metrics = @import("../shared/metrics.zig").Metrics;` is missing `pub`, causing a compile error for `src/root.zig:49` (`pub const Metrics = @import("system/throttled_system.zig").Metrics;`).
3. **`src/system/render_system.zig:8-30`**: Contains an unexported, unreferenced draft wrapper `fn RenderSystem(comptime T: type) type`. Its `render(self, dt: f32)` signature does not match `World.render(frame, alpha: f32)`, and it assigns `self.metrics.render_ns`, which does not exist on `Metrics`. It is NOT part of the public API contract.
