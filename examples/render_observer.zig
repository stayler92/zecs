//! Pure-data World with local platform Frame, user-defined input events in
//! Singleton(EventQueue(T)), and a FixedClock loop. Platform stays with the caller.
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

fn applyMoveEvents(world: *RenderWorld, dt: f32) void {
    var speed_x: f32 = 10.0;
    for (world.stores.move_events.get().items()) |ev| {
        speed_x += ev.dx;
    }
    for (world.stores.pos.valuesMut()) |*p| {
        p.x += speed_x * dt;
    }
    world.stores.move_events.getMut().clearRetainingCapacity();
}

fn renderSprites(world: *const RenderWorld, frame: *Frame, alpha: f32) void {
    _ = alpha;
    for (world.stores.sprite.entities(), world.stores.sprite.values()) |eid, s| {
        if (world.stores.pos.get(eid)) |p| {
            frame.drawSprite(p.x, p.y, s.glyph);
        }
    }
}

pub fn main() !void {
    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_alloc.deinit();
    const allocator = safe_alloc.allocator();

    var platform = Platform.init();

    var world = RenderWorld.init(allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 0, .y = 1 });
    try world.addComponent(e, .sprite, .{ .glyph = 'A' });

    // Push a platform-agnostic event into World's EventQueue singleton
    try world.stores.move_events.getMut().push(world.allocator, .{ .dx = 0.0 });

    var clock = ecs.FixedClock.init(0.5, 5);
    clock.accumulate(0.5);
    while (clock.step()) {
        applyMoveEvents(&world, clock.step_dt);
    }

    var frame = platform.beginFrame();
    renderSprites(&world, &frame, clock.alpha());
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
