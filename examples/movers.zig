//! Minimal zecs program: pure-data World with a packed pos+vel FullOwning group
//! and a FixedClock simulation loop.
const std = @import("std");
const ecs = @import("ecs");

const Position = struct { x: f32, y: f32 };
const Velocity = struct { dx: f32, dy: f32 };

const Stores = struct {
    pos: ecs.SparseSet(Position),
    vel: ecs.SparseSet(Velocity),
};

const Groups = struct {
    movers: ecs.FullOwning(.{ .pos, .vel }),
};

const MoversWorld = ecs.World(.{
    .stores = Stores,
    .groups = Groups,
});

fn moveStep(world: *MoversWorld, dt: f32) void {
    const g = world.groupView(.movers).groupSlice();
    for (g.pos, g.vel) |*p, v| {
        p.x += v.dx * dt;
        p.y += v.dy * dt;
    }
}

pub fn main() !void {
    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_alloc.deinit();
    const allocator = safe_alloc.allocator();

    var world = MoversWorld.init(allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e, .vel, .{ .dx = 10, .dy = 20 });

    var clock = ecs.FixedClock.init(0.25, 5);
    clock.accumulate(0.5);
    while (clock.step()) {
        moveStep(&world, clock.step_dt);
    }

    const p = world.getComponent(e, .pos).?;
    std.debug.assert(p.x == 5.0 and p.y == 10.0);
    std.debug.print("pos = ({d:.1}, {d:.1})\n", .{ p.x, p.y });
}
