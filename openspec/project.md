# zecs — OpenSpec Project Context

## Purpose

**zecs** is a comptime-parameterized, data-oriented entity-component-system (ECS) library written in Zig. Entities are numeric IDs paired with generation counters; components are plain data stored in typed, contiguous dense arrays; systems are concrete structs walked in declaration order during `tick`; render systems are concrete structs walked in declaration order during `render`; and optional EnTT-style full-owning groups keep multi-component intersections packed in aligned dense prefixes.

This OpenSpec suite is reverse-engineered as-is from the current repository working tree (**0.1.3** plus uncommitted render-system additions) with `src/` as the authoritative source of truth.

## Tech Stack & Packaging

| Property | Value |
|---|---|
| Language & toolchain | Zig **0.17.0** (`minimum_zig_version = "0.17.0"`) |
| Package name (`build.zig.zon`) | `zecs` (`version = "0.1.3"`) |
| Exported module (`build.zig`) | `ecs` (`src/root.zig`) |
| External dependencies | None (`.dependencies = .{}`) |
| Stability policy | **0.x unstable** — consumers MUST pin a SemVer tag without `v` prefix (e.g., `#0.1.3`), never `main` |
| License | MIT |

## Non-Negotiable Architectural Constraints

1. **Zero Runtime Registry / Scheduler / System Vtables**:
   - `Stores`, `Systems`, `Groups`, and `RenderSystems` are plain Zig structs resolved entirely at comptime.
   - zecs MUST NOT introduce a runtime component registry, a system vtable, or a dynamic scheduler.
2. **Declaration Order Is Causality**:
   - `Stores` field order governs `init`, `deinit`, `runMemoryPressurePass`, `clearTickScoped`, `clearEntityComponents`, and `advanceRingBuffers` traversal.
   - `Systems` field order is the sole mechanism enforcing producer-before-handler execution order during `World.tick(dt)`.
   - `RenderSystems` field order is draw order during `World.render(frame, alpha)`.
3. **In-Place World Initialization & Non-Movability**:
   - Worlds MUST be initialized in place: `var world: W = undefined; world.init(allocator);` before any entity creation or store insertion.
   - A `World` MUST NOT be copied or moved after `init` because group hooks, `FullOwningGroup` views, `ComponentStore(T)` handles, and system store pointers hold addresses into `self.stores` and `self.groups`.
4. **Duck-Typed Store Discovery (`@hasDecl`)**:
   - `World` discovers optional store behavior strictly at comptime via `@hasDecl`:

| Declaration | Required? | World Invocation Point |
|---|---|---|
| `init(allocator) Self` / `deinit(*Self) void` | Mandatory | `World.init` / `World.deinit` |
| `tickPressurePass(*Self, EntityIdType) !void` | Optional | Start of `World.tick` and new-ID branch of `World.createEntity` |
| `remove(*Self, EntityIdType) bool\|void` | Optional | `World.destroyEntity` / `World.clearEntityComponents` |
| `clearTickScoped(*Self) void` | Optional | End of `World.tick`, after all systems run |
| `advance(*Self) void` | Optional | `World.advanceRingBuffers` (orchestrator call after `render`) |

5. **Orchestrator Boundary**:
   - The external orchestrator owns the `Input source`, platform resources (`beginFrame` / `present`), fixed-timestep loop, and interpolation `alpha`.
   - `World` is unaware of input polling hardware, platform APIs, or scene stacks. Planned `Scene` / `Platform` primitives are explicitly out of scope for this specification.

## Domain Vocabulary

Normative terms from `CONTEXT.md`. Specifications and code MUST use these terms and avoid the listed synonyms.

| Term | Definition | Avoid |
|---|---|---|
| **Entity** | Numeric ID paired with a generation counter; holds no data of its own | object, actor, game object |
| **Component** | Plain data attached to an entity; has no behavior | property, attribute |
| **Store** | Container mapping entities to components of one type; owns memory (`Sparse index` + `Dense array`) | pool, registry, repository |
| **System** | Concrete struct with `update(dt)` walked by `World.tick` | manager, service, processor, render system |
| **Render system** | Concrete struct with `render(frame, alpha)` walked by `World.render` | system, renderer, render pass |
| **World** | Top-level owner of stores, groups, systems, and render systems | scene, engine |
| **Dense array** | Contiguous component value array inside a store; hot-loop iteration target | buffer, backing array |
| **Sparse index** | Mapping from entity ID to dense array position | lookup table, index |
| **ComponentStore(T)** | Fat-pointer vtable erasing concrete store implementation while preserving comptime `T` | interface, trait, virtual store |
| **Memory pressure pass** | Pre-tick `tickPressurePass(entity_budget)` growth phase on concrete stores | resize pass, allocation phase |
| **Full-owning group** | EnTT-style packed prefix `[0..size)` across ≥2 `SparseSet` fields | archetype, query cache |
| **RingBufferedSparseSet(T, N)** | Store holding `N` value arrays behind one sparse index and entity-ID list | double buffer, triple buffer, ring buffer store |
| **Input source** | External poller that writes raw device state into `InputState` pre-tick | input system, input handler, input provider |
| **InputState** | Singleton-shaped store holding raw key/mouse snapshot for the current tick | input component, input buffer |
| **Command** | Typed, tick-scoped request to mutate simulation state | event, intent, message |
| **CommandQueues(Queues)** | Store holding one `ArrayList` per command type with `clearTickScoped` | event bus, intent registry |
| **Generation** | Counter incremented on entity destruction to detect stale `EntityRef` handles | version, epoch |

## Capability Specifications

| Capability | Spec Path | Source Files |
|---|---|---|
| World Orchestration | [`openspec/specs/world-orchestration/spec.md`](specs/world-orchestration/spec.md) | `src/world.zig`, `src/root.zig` |
| Entity Lifecycle | [`openspec/specs/entity-lifecycle/spec.md`](specs/entity-lifecycle/spec.md) | `src/entity/constants.zig`, `src/world.zig` |
| Component Storage | [`openspec/specs/component-storage/spec.md`](specs/component-storage/spec.md) | `src/store/*.zig` |
| Full-Owning Groups | [`openspec/specs/full-owning-groups/spec.md`](specs/full-owning-groups/spec.md) | `src/group/group.zig`, `src/store/sparse_set.zig`, `src/world.zig` |
| Queries | [`openspec/specs/queries/spec.md`](specs/queries/spec.md) | `src/query/query.zig`, `src/world.zig` |
| Systems & Rendering | [`openspec/specs/systems-and-rendering/spec.md`](specs/systems-and-rendering/spec.md) | `src/world.zig`, `src/system/*.zig`, `src/shared/*.zig`, `examples/render_observer.zig` |
| Commands & Input | [`openspec/specs/commands-and-input/spec.md`](specs/commands-and-input/spec.md) | `src/command/command_queues.zig`, `src/input/input_state.zig`, `src/world.zig` |

## Build & Verification Commands

- Formatting check: `zig fmt --check .`
- Unit tests (pulled in via `src/root.zig` `refAllDecls`): `zig build test`
- Examples (`examples/movers.zig` and `examples/render_observer.zig`): `zig build example`
- Test constraint: tests MUST NOT call `std.debug.print` (Zig listen-runner treats stderr output during tests as a failure).

## Reverse-Engineering Audit Notes (Working Tree Baseline)

This specification captures the working tree as-is without modifying source files. The following non-exported modules and uncommitted WIP notes remain:

1. **Unexported broken draft — `src/system/render_system.zig:8-30`**: Defines a private `fn RenderSystem(comptime T: type) type` wrapper that is neither exported from `src/root.zig` nor referenced anywhere. Its `render(self, dt: f32)` signature conflicts with `World.render(frame, alpha: f32)`, and it references a nonexistent `self.metrics.render_ns` field (`src/shared/metrics.zig` only defines `update_ns`).
2. **Internal unexported utility — `src/store/sparse_set_sort.zig`**: `SparseSetGroupSorter(T)` was removed from `src/root.zig` exports in `0.1.3` (superseded by live hook-driven full-owning groups), but its unit tests remain pulled in via `src/root.zig:53`.
3. **Minor doc vs code observation**: `docs/01-data-storage.md` states `SparseSet.clear` on a hooked store "panics in safe builds"; in `src/store/sparse_set.zig:78-80`, the check uses unconditional `@panic(...)` rather than `std.debug.assert`, so it panics in all build modes whenever `group_hook != null`.
