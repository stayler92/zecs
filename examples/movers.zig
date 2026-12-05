//! Minimal zecs program: pure-data World with a packed pos+vel FullOwning group,
//! EventQueue telemetry, FixedClock simulation loop, and a comptime Schedule
//! executed identically via both `runSingleThreaded` and `runMultiThreaded`.
const std = @import("std");
const ecs = @import("ecs");

const Position = struct { x: f32, y: f32 };
const Velocity = struct { dx: f32, dy: f32 };
const StepEvent = struct { moved: usize };
const StepStats = struct { total_moved: usize = 0 };

const Stores = struct {
    pos: ecs.SparseSet(Position),
    vel: ecs.SparseSet(Velocity),
    step_events: ecs.Singleton(ecs.EventQueue(StepEvent)),
    stats: ecs.Singleton(StepStats),
};

const Groups = struct {
    movers: ecs.FullOwning(.{ .pos, .vel }),
};

const MoversWorld = ecs.World(.{
    .stores = Stores,
    .groups = Groups,
});

const SimCtx = struct {
    dt: f32,
};

const MoveSystem = struct {
    pub fn run(
        ctx: SimCtx,
        movers: ecs.Group(.movers, .{
            .pos = ecs.Write(Position),
            .vel = ecs.Read(Velocity),
        }),
        events: ecs.EventWriter(StepEvent),
    ) !void {
        const g = movers.slice();
        for (g.pos, g.vel) |*p, v| {
            p.x += v.dx * ctx.dt;
            p.y += v.dy * ctx.dt;
        }
        try events.push(.{ .moved = g.entities.len });
    }
};

const TallyStepsSystem = struct {
    pub fn run(
        events: ecs.EventReader(StepEvent),
        stats: ecs.WriteSingleton(StepStats),
    ) void {
        for (events.items()) |ev| {
            stats.getMut().total_moved += ev.moved;
        }
    }
};

const ClearStepsSystem = struct {
    pub fn run(events: ecs.WriteSingleton(ecs.EventQueue(StepEvent))) void {
        events.getMut().clearRetainingCapacity();
    }
};

const FixedSimSchedule = ecs.Schedule(MoversWorld, SimCtx, .{
    ecs.stage(.integrate, .{MoveSystem}),
    ecs.stage(.telemetry, .{ TallyStepsSystem, ClearStepsSystem }),
});

fn runSimulation(allocator: std.mem.Allocator, maybe_io: ?std.Io) !struct { pos: Position, moved: usize } {
    var world = MoversWorld.init(allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e, .vel, .{ .dx = 10, .dy = 20 });

    var sched = try FixedSimSchedule.init(allocator);
    defer sched.deinit();

    var clock = ecs.FixedClock.init(0.25, 5);
    clock.accumulate(0.5);
    while (clock.step()) {
        if (maybe_io) |io| {
            try sched.runMultiThreaded(&world, .{ .dt = clock.step_dt }, io);
        } else {
            try sched.runSingleThreaded(&world, .{ .dt = clock.step_dt });
        }
    }

    return .{
        .pos = world.getComponent(e, .pos).?.*,
        .moved = world.stores.stats.get().total_moved,
    };
}

pub fn main() !void {
    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_alloc.deinit();
    const allocator = safe_alloc.allocator();

    // 1. Single-threaded execution (zero threads, zero atomics, no std.Io)
    const st = try runSimulation(allocator, null);

    // 2. Multi-threaded Task DAG execution on Zig 0.17 std.Io.Threaded
    var threaded: std.Io.Threaded = .init(allocator, .{ .async_limit = .limited(2) });
    defer threaded.deinit();
    const mt = try runSimulation(allocator, threaded.io());

    std.debug.assert(st.pos.x == 5.0 and st.pos.y == 10.0);
    std.debug.assert(st.pos.x == mt.pos.x and st.pos.y == mt.pos.y);
    std.debug.assert(st.moved == 2 and mt.moved == 2);
    std.debug.print("pos = ({d:.1}, {d:.1}), moved = {d} (ST == MT)\n", .{
        mt.pos.x,
        mt.pos.y,
        mt.moved,
    });
}
