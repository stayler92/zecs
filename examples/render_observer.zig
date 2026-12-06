//! Pure-data World with caller-owned Platform/Frame, user-defined EventQueue,
//! FixedClock loop, and separate FixedSim + strictly read-only Render schedules
//! sharing one World with typed RunCtx.
const std = @import("std");
const ecs = @import("ecs");

const Position = struct { x: f32, y: f32 };
const Sprite = struct { glyph: u8 };

/// Game-specific input event — schemas stay outside zecs core.
const MoveEvent = struct {
    dx: f32,
};

const max_sprites = 8;

const DrawnSprite = struct {
    x: f32,
    y: f32,
    glyph: u8,
};

/// Draw surface for one view.
const Frame = struct {
    sprites: *[max_sprites]DrawnSprite,
    count: *usize,

    pub fn drawSprite(self: *Frame, x: f32, y: f32, glyph: u8) void {
        if (self.count.* == max_sprites) return;
        self.sprites[self.count.*] = .{ .x = x, .y = y, .glyph = glyph };
        self.count.* += 1;
    }
};

/// Platform resources owned by the caller.
const Platform = struct {
    sprites: [max_sprites]DrawnSprite = undefined,
    count: usize = 0,
    presented: usize = 0,

    pub fn init() Platform {
        return .{};
    }

    pub fn beginFrame(self: *Platform) Frame {
        self.count = 0;
        return .{ .sprites = &self.sprites, .count = &self.count };
    }

    pub fn present(self: *Platform) void {
        self.presented += 1;
    }
};

const Stores = struct {
    pos: ecs.SparseSet(Position),
    sprite: ecs.SparseSet(Sprite),
    move_events: ecs.Singleton(ecs.EventQueue(MoveEvent)),
};

const RenderWorld = ecs.World(.{ .stores = Stores });

const SimCtx = struct {
    dt: f32,
};

const RenderCtx = struct {
    frame: *Frame,
    alpha: f32,
};

const ApplyMoveEventsSystem = struct {
    pub fn run(
        ctx: SimCtx,
        events: ecs.EventReader(MoveEvent),
        pos: ecs.Write(Position),
    ) void {
        var speed_x: f32 = 10.0;
        for (events.items()) |ev| {
            speed_x += ev.dx;
        }
        for (pos.valuesMut()) |*p| {
            p.x += speed_x * ctx.dt;
        }
    }
};

const ClearMoveEventsSystem = struct {
    pub fn run(events: ecs.WriteSingleton(ecs.EventQueue(MoveEvent))) void {
        events.getMut().clearRetainingCapacity();
    }
};

const DrawSpritesSystem = struct {
    pub const thread_affinity = .main_thread;

    pub fn run(
        ctx: RenderCtx,
        pos: ecs.Read(Position),
        sprite: ecs.Read(Sprite),
    ) void {
        _ = ctx.alpha;
        for (sprite.entities(), sprite.values()) |eid, s| {
            const p = pos.get(eid) orelse continue;
            ctx.frame.drawSprite(p.x, p.y, s.glyph);
        }
    }
};

const FixedSimSchedule = ecs.Schedule(RenderWorld, SimCtx, .{
    ecs.stage(.sim, .{ ApplyMoveEventsSystem, ClearMoveEventsSystem }),
});

const RenderSchedule = ecs.Schedule(RenderWorld, RenderCtx, .{
    ecs.stage(.render, .{DrawSpritesSystem}),
});

comptime {
    // Compile-time proof that RenderSchedule only takes read-only views over World.
    std.debug.assert(RenderSchedule.is_read_only);
}

pub fn main() !void {
    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_alloc.deinit();
    const allocator = safe_alloc.allocator();

    var threaded: std.Io.Threaded = .init(allocator, .{ .async_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();

    var platform = Platform.init();

    var world = RenderWorld.init(allocator);
    defer world.deinit();

    var sim_sched = try FixedSimSchedule.init(allocator);
    defer sim_sched.deinit();

    var render_sched = try RenderSchedule.init(allocator);
    defer render_sched.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 0, .y = 1 });
    try world.addComponent(e, .sprite, .{ .glyph = 'A' });

    // Push a platform-agnostic event into World's EventQueue singleton
    try world.stores.move_events.getMut().push(world.allocator, .{ .dx = 0.0 });

    // Drive FixedSimSchedule via FixedClock (multi-threaded)
    var clock = ecs.FixedClock.init(0.5, 5);
    clock.accumulate(0.5);
    while (clock.step()) {
        try sim_sched.runMultiThreaded(&world, .{ .dt = clock.step_dt }, io);
    }

    // Drive strictly read-only RenderSchedule on *const RenderWorld (single-threaded)
    var frame = platform.beginFrame();
    const const_world: *const RenderWorld = &world;
    try render_sched.runSingleThreaded(const_world, .{
        .frame = &frame,
        .alpha = clock.alpha(),
    });
    platform.present();

    const p = world.getComponent(e, .pos).?;
    std.debug.assert(p.x == 5 and p.y == 1);
    std.debug.assert(platform.presented == 1);
    std.debug.assert(platform.count == 1);
    std.debug.assert(platform.sprites[0].x == 5);
    std.debug.assert(platform.sprites[0].y == 1);
    std.debug.assert(platform.sprites[0].glyph == 'A');
    std.debug.print("drew glyph {c} at ({d:.1}, {d:.1})\n", .{
        platform.sprites[0].glyph,
        platform.sprites[0].x,
        platform.sprites[0].y,
    });
}
