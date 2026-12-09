# zecs

A comptime [entity-component-system](https://en.wikipedia.org/wiki/Entity_component_system)
library for [Zig](https://ziglang.org/) 0.17.

`World` is pure, unpinned columnar data: generational `EntityRef` handles
(even = alive, odd = dead/recycled), unmanaged paged `SparseSet(T)` stores,
`Singleton(T)` resources, and hook-free EnTT-style **full-owning groups**.
Execution is handled separately by comptime-verified `Schedule`s with typed
access views, automatic conflict-graph analysis, deterministic inter-stage
command/event sync points, and both single-threaded and multi-threaded
(`std.Io.Group`) Task DAG backends.

Follows [SemVer](https://semver.org/) starting at **1.0.0**. Pin consumers to a release tag, never a branch.

## Install

```zig
// build.zig.zon — after:
//   zig fetch --save git+https://github.com/stayler92/zecs#1.2.0
```

```zig
// build.zig
const zecs_dep = b.dependency("zecs", .{
    .target = target,
    .optimize = optimize,
});
mod.addImport("ecs", zecs_dep.module("ecs"));
```

```zig
const ecs = @import("ecs");
```

The package name is `zecs`. The module you import is `ecs`.

Requires **Zig 0.17.0**.

## Quick start

```zig
const std = @import("std");
const ecs = @import("ecs");

const Position = struct { x: f32, y: f32 };
const Velocity = struct { dx: f32, dy: f32 };
const SimCtx = struct { dt: f32 };

const Stores = struct {
    pos: ecs.SparseSet(Position),
    vel: ecs.SparseSet(Velocity),
};
const Groups = struct {
    movers: ecs.FullOwning(.{ .pos, .vel }),
};
const MyWorld = ecs.World(.{ .stores = Stores, .groups = Groups });

const MoveSystem = struct {
    pub fn run(
        ctx: SimCtx,
        movers: ecs.Group(.movers, .{
            .pos = ecs.Write(Position),
            .vel = ecs.Read(Velocity),
        }),
    ) void {
        const g = movers.slice();
        for (g.pos, g.vel) |*p, v| {
            p.x += v.dx * ctx.dt;
            p.y += v.dy * ctx.dt;
        }
    }
};

const SimSchedule = ecs.Schedule(MyWorld, SimCtx, .{
    ecs.stage(.update, .{MoveSystem}),
});

pub fn run(allocator: std.mem.Allocator) !void {
    var world = MyWorld.init(allocator);
    defer world.deinit();

    var sched = try SimSchedule.init(allocator);
    defer sched.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e, .vel, .{ .dx = 10, .dy = 20 });

    var clock = ecs.FixedClock.init(1.0 / 60.0, 5);
    clock.accumulate(1.0 / 30.0);
    while (clock.step()) {
        try sched.runSingleThreaded(&world, .{ .dt = clock.step_dt });
        // Or multi-threaded over Zig 0.17 std.Io:
        // try sched.runMultiThreaded(&world, .{ .dt = clock.step_dt }, io);
    }
}
```

Runnable examples live in [`examples/movers.zig`](examples/movers.zig) (groups,
`EventQueue`, `FixedClock`, ST + MT schedule parity),
[`examples/render_observer.zig`](examples/render_observer.zig) (separate
fixed-step simulation + strictly read-only `*const World` render schedule), and
[`examples/combat.zig`](examples/combat.zig) (`ecs.Entities` target tracking,
subset-typed deferred `Commands`, ABA-safe recycling, and `World.clearEntities()`):

```sh
zig version        # 0.17.0
zig fmt --check .
zig build test
zig build example
```

## What you get

| Piece | Role |
|-------|------|
| `World(Config)` / `Empty` | Pure-data unpinned world owning entity registry, uniform stores, `FullOwning` group state, bundle `spawn`, `groupSize`, `Snapshot`, Save/Load registry hooks (`entityRegistry`, `loadEntityRegistry`), and bulk/selective resets (`clearEntities`, `destroyAllInStore`, `clearEventQueues`) |
| `EntityRef` / `EntityReserver` | Even/odd generational handles (`isAlive`, `deref`, `ref`) + lock-free atomic reservation for parallel spawns |
| `SparseSet(T)` | Unmanaged paged sparse set (O(1) non-hashing lookup, lazy pages, SoA dense slices, zero-byte ZST tags, capacity-retaining `copyFrom`, strong OOM safety) |
| `Singleton(T)` | Value-carrying global resource (`Singleton(?T)` for optional) with comptime `init` / `deinit` |
| `FullOwning` / `Group` | Comptime hook-free packed dense prefix across ≥ 2 `SparseSet` fields (`world.syncGroups()` escape hatch for bulk loads) |
| `Commands(SubsetStores)` | Subset-typed deferred structural command buffer (`spawn`, `spawnWithBundle`, `destroy`, `add`, `addBundle`, `remove`) flushing into any superset `World` |
| `EventQueue(T)` | Unmanaged multi-reader event queue (`Singleton(EventQueue(T))`) with O(1) `swap()` for double-buffering |
| `FixedClock` | Pure-logic fixed-timestep accumulator (`f64`), debt clamp, step drain, and render interpolation `alpha()` |
| `Schedule` / `stage` / `ConflictGraph` | Comptime access-verified multi-stage scheduler with deterministic sync points, `.main_thread` affinity, and ST + MT (`std.Io`) runners |
| `Read` / `Write` / `ReadSingleton` / `WriteSingleton` | Compiler-enforced system views (`*Field` variants disambiguate duplicate types); `Write` omits structural mutations |
| `join` / `joinExclude` | Pure local multi-store intersection iterators over `Read`/`Write` views and `*SparseSet` pointers with dynamic smallest-driver selection |
| `Entities` / `EventReader` / `EventWriter` | Read-only entity liveness view (`isAlive`, `deref`, `ref`) and parallel-safe staged event views |
| `MergeStructs` / `SlidingWindow` | Comptime struct composition (`SimStores` + `RenderStores`) and fixed-capacity chronological ring |
| `log` / `LogLevel` / `LogCategory` | Comptime-strippable debug logging (`std.log.scoped(.zecs)`) with runtime level & subsystem category filtering |

## Snapshots, Rollback & Save/Load

`World.Snapshot(options)` provides an unmanaged, dense-only snapshot container for deterministic rollback rings, undo/redo stacks, and test checkpoints:

- **Safe by default**: Captures `next_entity`, `generations`, exact `recycled` LIFO stack order, all `.entity_store` fields in exact dense order, and `FullOwning` group prefix sizes; excludes all `.singleton` fields by default.
- **Zero-alloc steady state**: Stores flat dense arrays (`entity_ids` + `values`) with zero sparse pages, so warmed rollback rings perform pure contiguous `@memcpy` with zero heap allocations on `capture` and `restore`.
- **Comptime guardrails**: Opt in POD singletons via `.singletons = .{ ... }` (rejects `deinit`-declaring types recursively) and opt out derived cache stores via `.exclude_stores = .{ ... }` (cleared retaining capacity on `restore`; rejects partial `FullOwning` group splits).

```zig
const RollbackSnap = MyWorld.Snapshot(.{
    .singletons = .{ .game_state },
    .exclude_stores = .{ .spatial_cache },
});

var ring: [64]RollbackSnap = @splat(.empty);
defer for (&ring) |*s| s.deinit(allocator);

try ring[tick % 64].capture(allocator, &world);
try ring[target_tick % 64].restore(&world);
```

For external disk/wire serialization without touching private `World` fields, inspect the registry with `const reg = world.entityRegistry();` (`ecs.EntityRegistryView`), restore it with `try world.loadEntityRegistry(gens, maybe_recycled)` (validating all invariants and clearing entity stores atomically; pass `null` for `recycled` to rebuild deterministically from odd generations), bulk-load your stores, and call `world.syncGroups()`.

## Debug logging

`zecs` includes deep internal logging covering `World` lifecycle & stale-ref diagnostics, `FullOwning` group packing/unpacking/drift, `SparseSet` page & swap activity, `Commands` queueing/flushing, `EventQueue` merges, `Schedule` DAG plans & stage/system dispatch, `TaskDagRunner` edge unlocks, and `FixedClock` clamping:

- **Compiled out in release builds**: Logging compiles to zero bytes and zero codegen in `ReleaseSafe`, `ReleaseFast`, and `ReleaseSmall` by default.
- **Opt-in in Debug builds**: Starts at `.off` by default so normal runs and tests stay quiet. Toggle dynamically at runtime (lock-free, thread-safe):

```zig
// Ordered levels: .off, .err, .warn, .info, .debug, .trace
ecs.log.setLevel(.debug); // frame/stage/entity/flush visibility
ecs.log.setLevel(.trace); // deep per-component, group swap, and DAG edge tracing

// Optional: focus on specific subsystems at 60 FPS (defaults to .all)
ecs.log.setCategories(.{ .group = true, .commands = true, .schedule = true });
```

- **Build-time options** (CLI or `b.dependency("zecs", .{ ... })`):
  - `log_level` (`off|err|warn|info|debug|trace`, default `off`): initial runtime level when logging is compiled in.
  - `enable_logging` (`bool`, default `optimize == .debug`): force logging on in a release build or compile it out in Debug.
- **Output routing**: Emits via `std.log.scoped(.zecs)` with `[category]` prefixes so your app's `std.options.logFn` controls destination and formatting (or install a direct callback in Debug builds with `ecs.log.setSink(...)`).

## Core design choices

- **Pure data `World`**: `World.init(allocator)` returns by value with zero self-referential pointers; compose multiple independent `Schedule`s (fixed sim, frame update, strictly read-only `*const World` render) over one `World`.
- **Direct slice iteration (no `Query` DSL)**: Systems declare `Read`/`Write` and `Group` parameters directly and iterate slices with plain Zig `for` loops (zero extra scheduling overhead, named variables, natural early-outs and optional lookups).
- **Safe parallel scheduling by construction**: `Write(T)` permits value mutation only; structural edits go through per-system `*Commands(SubsetStores)` (or exclusive `*World` barriers) and flush in deterministic system declaration order at each stage boundary. Note that while command flush and event merge order are strictly declaration-ordered, numeric `EntityRef` IDs reserved concurrently via `Commands.spawn()` across parallel systems under `runMultiThreaded` reflect thread arrival order at the shared lock-free `EntityReserver`.
- **Platform-agnostic core**: Input devices, rendering, audio, and windowing stay in the caller's platform layer and communicate via `RunCtx` and `EventQueue(T)`.

## Specifications & Backlog

- Durable behavioral specs live in [`openspec/specs/`](openspec/specs/) (`component-storage`, `world-data-model`, `world-snapshots`, `event-and-clock`, `system-access`, `schedule-runtime`, `entity-liveness`).
- Upcoming work and YAGNI-gated follow-ups are tracked in [`BACKLOG.md`](BACKLOG.md).

## Versioning

- Follows [SemVer](https://semver.org/) starting at `1.0.0`.
- Tags are `MAJOR.MINOR.PATCH` with **no `v` prefix** (`1.2.0`).
- `zig fetch --save git+https://github.com/stayler92/zecs#1.2.0`
- Do not pin `main` / `develop`.

## License

[MIT](LICENSE) © Samuel Tayler 2026
