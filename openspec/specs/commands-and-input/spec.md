# Commands and Input Specification

## Purpose

Defines the tick-scoped command pipeline (`CommandQueues(Queues)`) for structured cross-system mutation requests and the pre-tick raw device snapshot store (`InputState`, `Key`, `MouseButton`, `Vec2`).

**Authoritative sources**: `src/command/command_queues.zig`, `src/input/input_state.zig`, `src/world.zig`, `docs/04-commands.md`.

## Requirements

### Requirement: CommandQueues(Queues) Tick-Scoped Command Store
`CommandQueues(comptime Queues: type) type` SHALL wrap a consumer-defined `Queues` struct alongside an `allocator: std.mem.Allocator`:
- Each field of `Queues` MUST support `deinit(allocator)` and `clearRetainingCapacity()` (for example, `std.ArrayListUnmanaged(Payload) = .empty`) and SHOULD provide a default value so `queues: Queues = .{}` initializes cleanly.
- `init(allocator)` SHALL return a `CommandQueues(Queues)` initialized with `allocator` and default-initialized `queues`.
- `deinit(self)` SHALL call `.deinit(self.allocator)` on every field of `self.queues` via comptime `inline for`.
- `clearTickScoped(self)` SHALL call `.clearRetainingCapacity()` on every field of `self.queues` via comptime `inline for`, opting into `World.tick`'s automatic post-system sweep via `@hasDecl(T, "clearTickScoped")`.

#### Scenario: Empty Queues struct is valid and a no-op
- **GIVEN** `CommandQueues(struct {})`
- **WHEN** `init(allocator)`, `clearTickScoped()`, and `deinit()` are called
- **THEN** all operations succeed as no-ops with zero allocations

#### Scenario: Appended commands are swept post-tick while retaining capacity
- **GIVEN** a `CommandQueues` store containing a queue with 2 appended command payloads
- **WHEN** `clearTickScoped()` runs (directly or at the end of `World.tick`)
- **THEN** `items.len` becomes `0`
- **AND** `capacity` remains `>= 2` so subsequent ticks avoid repeated allocations

#### Scenario: Producer-before-handler causality and EntityRef staleness discipline
- **GIVEN** a `World` where producer systems are declared before handler systems in `Systems`, and a command payload carries an `EntityRef` captured at emit time
- **WHEN** `world.tick(dt)` executes
- **THEN** producers push commands into `CommandQueues`, handlers consume them in the same tick and skip targets failing `isAlive(ref)`, and `World.tick` clears all queues before `world.render` runs so no command leaks into the next tick

---

### Requirement: InputState Raw Device Snapshot and Vocabulary Types
The library SHALL export:
- `Key` (`enum(u8)` with 45 variants: `space`, `enter`, `escape`, `backspace`, `tab`, `a`..`z`, `digit_0`..`digit_9`, `arrow_up`, `arrow_down`, `arrow_left`, `arrow_right`)
- `MouseButton` (`enum`: `left`, `right`, `middle`)
- `Vec2` (`struct { x: f32 = 0, y: f32 = 0 }`)
- `InputState` (`struct` storing edge sets `keys_pressed`, `keys_released`, `mouse_buttons_pressed`, `mouse_buttons_released`; level sets `keys_down`, `mouse_buttons_down`; and `mouse_pos: Vec2 = .{}`).

`InputState` SHALL implement World-compatible no-op `init(allocator)` and `deinit()`, omit `remove` / `tickPressurePass` / `clearTickScoped` / `advance`, and expose `clearEdges(self: *InputState) void`.

#### Scenario: Default and World-initialized InputState starts empty
- **GIVEN** an `InputState` constructed via `.{}` or `InputState.init(allocator)`
- **WHEN** inspected before any input source poll
- **THEN** all key and mouse button `EnumSet`s have count `0` and `mouse_pos` is `{ .x = 0, .y = 0 }`

#### Scenario: clearEdges resets frame transitions while preserving held level state
- **GIVEN** an `InputState` where `.space` is in `keys_pressed` and `keys_down`, `.escape` is in `keys_released`, and `.left` is in `mouse_buttons_pressed` and `mouse_buttons_down`
- **WHEN** `input_state.clearEdges()` is called
- **THEN** `keys_pressed`, `keys_released`, `mouse_buttons_pressed`, and `mouse_buttons_released` are all emptied
- **AND** `keys_down` still contains `.space` and `mouse_buttons_down` still contains `.left`

#### Scenario: Input source stays outside World
- **GIVEN** an external `Input source` owned by the orchestrator
- **WHEN** a frame runs
- **THEN** the orchestrator polls the `Input source` into `&world.stores.input_state` before `world.tick(dt)`
- **AND** simulation systems read `*InputState` directly without a vtable, while `World` remains unaware of the `Input source` implementation

## Traceability & Notes

- **Exports**: `CommandQueues` (`src/root.zig:40`), `InputState`, `Key`, `MouseButton`, `Vec2` (`src/root.zig:42-45`).
- **Implementation**: `src/command/command_queues.zig:15-40`, `src/input/input_state.zig:13-109`, `src/world.zig:247-251`.
- **Unit tests**: `src/command/command_queues.zig:48-70`, `src/input/input_state.zig:117-142`.
- **Note**: `World.tick` does NOT automatically call `InputState.clearEdges()`; edge clearing is explicitly owned by the `Input source` (start of poll), UI routing, or input translator system (`src/input/input_state.zig:97-100`).
