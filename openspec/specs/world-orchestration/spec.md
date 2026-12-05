# World Orchestration Specification

## Purpose

Defines the comptime-parameterized `World` family (`World`, `WorldWithGroups`, `WorldWithRender`, `WorldWithGroupsAndRender`, and `Empty`) that owns all concrete stores, group runtime state, simulation systems, render systems, and entity metadata, and drives `init`, `deinit`, `runMemoryPressurePass`, `tick`, `render`, and `advanceRingBuffers`.

**Authoritative sources**: `src/world.zig`, `src/root.zig`, `docs/00-overview.md`, `docs/01-data-storage.md`, `docs/03-systems.md`.

## Requirements

### Requirement: Comptime World Type Constructors and Shared Empty Marker
The library SHALL provide four comptime type constructors—`World(Stores, Systems)`, `WorldWithGroups(Stores, Systems, Groups)`, `WorldWithRender(Stores, Systems, RenderSystems)`, and `WorldWithGroupsAndRender(Stores, Systems, Groups, RenderSystems)`—plus a single shared zero-field `Empty` struct type so worlds omitting groups or render systems share one canonical type.

#### Scenario: Two-argument World aliases empty groups and empty render systems
- **GIVEN** valid `Stores` and `Systems` struct types
- **WHEN** a consumer instantiates `World(Stores, Systems)`
- **THEN** the resulting type is identical to `WorldWithGroups(Stores, Systems, Empty)` and `WorldWithGroupsAndRender(Stores, Systems, Empty, Empty)`
- **AND** `@sizeOf(@TypeOf(world.render_systems))` equals `0`
- **AND** no `GroupHook` is installed on any `SparseSet` field in `world.stores`

#### Scenario: Type metadata exports are exposed on the World type
- **GIVEN** any instantiated `World*` type `W`
- **WHEN** inspecting `W` at comptime
- **THEN** `W.StoresType` equals `Stores`
- **AND** `W.GroupsType` equals `Groups`

#### Scenario: Non-struct RenderSystems is rejected at comptime
- **GIVEN** a non-struct type (such as `void` or `u32`) passed as `RenderSystems`
- **WHEN** `WorldWithRender` or `WorldWithGroupsAndRender` is evaluated at comptime
- **THEN** compilation MUST fail with `@compileError("RenderSystems must be a struct")`

---

### Requirement: In-Place World Initialization and Binding Order
`World.init(self: *Self, allocator: std.mem.Allocator) void` SHALL initialize the `World` in place without returning a value copy. It MUST construct all `Stores` fields uniformly via `field.type.init(allocator)`, default-initialize all `Systems` and `RenderSystems` fields via `.{}`, initialize entity tracking (`next_entity = 0`, `recycled = .empty`, `generations = .empty`) and `groups = .{}`, and then bind live pointers in strict order:
1. Assign `self.groups.stores = &self.stores` and call `self.groups.wireHooks()`.
2. Walk `Systems` fields in declaration order and invoke `.init(self)` on each field whose type declares `init`.
3. Walk `RenderSystems` fields in declaration order and invoke `.init(self)` on each field whose type declares `init`.

A `World` MUST NOT be copied or moved after `init`, and callers MUST complete `init` before inserting components or creating entities.

#### Scenario: Stores, hooks, systems, and render systems bind to the live World address
- **GIVEN** an uninitialized `var world: W = undefined;`
- **WHEN** `world.init(allocator)` is called
- **THEN** every field in `world.stores` is initialized with `allocator`
- **AND** all full-owning group member stores receive non-null `group_hook` pointers referencing `&world.groups`
- **AND** every system in `world.systems` declaring `init` receives `&world` after hooks are wired
- **AND** every render system in `world.render_systems` declaring `init` receives `&world` after simulation systems bind

#### Scenario: Systems without an init declaration are valid
- **GIVEN** a system or render system struct that declares only `update(dt)` or `render(frame, alpha)` without `init`
- **WHEN** `world.init(allocator)` runs
- **THEN** the field is default-initialized via `.{}` and skipped cleanly during the bind phase

---

### Requirement: Uniform World Deinitialization
`World.deinit(self: *Self) void` SHALL release all allocator-owned memory held by the `World` (`recycled`, `generations`) and invoke `.deinit()` on every field of `self.stores` in declaration order.

#### Scenario: Deinit frees all World and Store allocations without leaks
- **GIVEN** a `World` initialized with a leak-checking allocator after entity creation, component insertion, and ticks
- **WHEN** `world.deinit()` is called
- **THEN** `recycled`, `generations`, and every store in `world.stores` release their memory cleanly with zero leaks

---

### Requirement: Duck-Typed Store Discovery
`World` SHALL discover optional store capabilities exclusively at comptime using `@hasDecl` on each field type of `Stores`:
- `tickPressurePass(entity_budget)` for the memory pressure pass
- `remove(id)` for per-entity component cleanup
- `clearTickScoped()` for post-tick queue sweeping
- `advance()` for ring/ping-pong store rotation

Store fields that omit an optional declaration MUST be skipped at comptime with zero runtime overhead.

#### Scenario: Mixed store types participate only in the phases they declare
- **GIVEN** a `Stores` struct containing a `SparseSet`, a `RingBufferedSparseSet`, a `SingletonStore`, an `InputState`, and a `CommandQueues`
- **WHEN** `world.tick(dt)`, `world.destroyEntity(ref)`, and `world.advanceRingBuffers()` execute
- **THEN** `tickPressurePass` runs only on `SparseSet` and `RingBufferedSparseSet`
- **AND** `clearTickScoped` runs only on `CommandQueues`
- **AND** `remove` runs only on `SparseSet` and `RingBufferedSparseSet`
- **AND** `advance` runs only on `RingBufferedSparseSet`

---

### Requirement: Memory Pressure Pass Execution
`World.runMemoryPressurePass(self: *Self) !void` SHALL pass `self.next_entity` as `entity_budget` to `tickPressurePass(budget)` on every store field in `self.stores` that declares `tickPressurePass`, in declaration order, propagating any allocation error.

#### Scenario: Memory pressure pass runs pre-tick with current entity budget
- **GIVEN** a `World` with `next_entity == N` and stores declaring `tickPressurePass`
- **WHEN** `world.runMemoryPressurePass()` is invoked directly or at the start of `world.tick(dt)`
- **THEN** each such store's `tickPressurePass(N)` is invoked in `Stores` declaration order
- **AND** if any store returns an error (e.g., `error.OutOfMemory`), `runMemoryPressurePass` returns that error immediately

---

### Requirement: Deterministic Simulation Tick Pipeline
`World.tick(self: *Self, dt: f32) !void` SHALL execute exactly three sequential phases:
1. Call `try self.runMemoryPressurePass()`.
2. Walk `Systems` fields in declaration order, calling `@field(self.systems, field.name).update(dt)`.
3. Walk `Stores` fields in declaration order, calling `.clearTickScoped()` on every store declaring it.

`World.tick` MUST NOT invoke any `RenderSystems`.

#### Scenario: Earlier system writes are immediately visible to later systems in the same tick
- **GIVEN** `Systems` declaring `add_one` followed by `mul_ten` over the same `health` store containing value `5`
- **WHEN** `try world.tick(0.016)` executes
- **THEN** `add_one.update(0.016)` runs first (`5 -> 6`)
- **AND** `mul_ten.update(0.016)` runs second (`6 -> 60`), yielding `60` rather than `51`

#### Scenario: Tick passes dt to every system and sweeps tick-scoped stores afterward
- **GIVEN** a `World` with a simulation system and a `CommandQueues` store containing queued commands
- **WHEN** `try world.tick(0.033)` completes
- **THEN** the system received `dt == 0.033`
- **AND** all queues in `CommandQueues` have length `0` while retaining capacity
- **AND** no render system was invoked

---

### Requirement: Render Walk Execution
`World.render(self: *Self, frame: anytype, alpha: f32) void` SHALL return immediately if `RenderSystems` has zero fields; otherwise it SHALL call `.render(frame, alpha)` on every field of `self.render_systems` in declaration order, forwarding `frame` and `alpha` unchanged.

#### Scenario: Render systems run in declaration order with post-tick store state
- **GIVEN** `RenderSystems` declaring `first` followed by `second`
- **WHEN** the orchestrator calls `try world.tick(dt)` followed by `world.render(&frame, 0.25)`
- **THEN** `first.render(&frame, 0.25)` runs before `second.render(&frame, 0.25)`
- **AND** `first` observes component values mutated during `world.tick(dt)`

#### Scenario: Render on a World with Empty render systems is a no-op
- **GIVEN** a `World(Stores, Systems)` (where `RenderSystems == Empty`)
- **WHEN** `world.render(.{}, 0)` is called
- **THEN** it compiles and performs no work

---

### Requirement: Ring-Buffer Advancement
`World.advanceRingBuffers(self: *Self) void` SHALL iterate `Stores` fields in declaration order and call `.advance()` on every store field whose type declares `advance`. When no store declares `advance`, it MUST be a no-op.

#### Scenario: Advance rotates both ring-buffered and double-buffered stores while leaving plain stores intact
- **GIVEN** a `World` with a `RingBufferedSparseSet(i32, 2)`, a `DoubleBufferedSparseSet(i32)`, and a `SparseSet(i32)`
- **WHEN** `world.advanceRingBuffers()` is called after `world.render`
- **THEN** the `RingBufferedSparseSet` rotates `write_idx` to `(write_idx + 1) % 2`
- **AND** the `DoubleBufferedSparseSet` drains pending commands and flips `back_idx ^= 1`
- **AND** the plain `SparseSet` is unaffected

## Traceability & Notes

- **Exports**: `World`, `WorldWithGroups`, `WorldWithRender`, `WorldWithGroupsAndRender`, `Empty` (`src/root.zig:6-10`, `src/world.zig:59-91`).
- **Implementation**: `makeWorld` (`src/world.zig:93-367`).
- **Unit tests**: `src/world.zig` lines `401-481` (tick & system order), `1136-1175` (empty groups & `advanceRingBuffers`), `1177-1331` (render walk & `Empty` render systems).
- **Orchestrator frame contract**: `poll input → world.tick(dt) → beginFrame → world.render(&frame, alpha) → present → world.advanceRingBuffers()`. Platform lifecycle stays outside `World`.
