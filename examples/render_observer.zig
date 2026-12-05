//! Render systems live on the World. Platform stays with the orchestrator.
//! SpritePass blends previousSlice toward currentSlice with alpha and never names Platform.
const std = @import("std");
const ecs = @import("ecs");

const Position = struct { x: f32, y: f32 };
const Sprite = struct { glyph: u8 };

const max_sprites = 8;

const DrawnSprite = struct {
    x: f32,
    y: f32,
    glyph: u8,
};

/// Draw surface for one view. Render systems draw through this type.
const Frame = struct {
    sprites: *[max_sprites]DrawnSprite,
    count: *usize,

    pub fn drawSprite(self: *Frame, x: f32, y: f32, glyph: u8) void {
        if (self.count.* == max_sprites) return;
        self.sprites[self.count.*] = .{ .x = x, .y = y, .glyph = glyph };
        self.count.* += 1;
    }
};

/// Consumer resources. The orchestrator owns this; render systems never name it.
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
    pos: ecs.RingBufferedSparseSet(Position, 2),
    sprite: ecs.SparseSet(Sprite),
};

const MoveSystem = struct {
    pos: ecs.ComponentStore(Position) = undefined,

    pub fn init(self: *@This(), world: anytype) void {
        self.pos = world.stores.pos.componentStore();
    }

    pub fn update(self: *@This(), dt: f32) void {
        for (self.pos.denseSlice()) |*p| {
            p.x += 10 * dt;
        }
    }
};

const SpritePass = struct {
    pos: *ecs.RingBufferedSparseSet(Position, 2) = undefined,
    sprite: ecs.ComponentStore(Sprite) = undefined,

    pub fn init(self: *@This(), world: anytype) void {
        self.pos = &world.stores.pos;
        self.sprite = world.stores.sprite.componentStore();
    }

    pub fn render(self: *@This(), frame: *Frame, alpha: f32) void {
        const prev = self.pos.previousSlice();
        const curr = self.pos.currentSlice();
        const sprites = self.sprite.denseSlice();
        for (prev, curr, sprites) |p, c, s| {
            frame.drawSprite(
                p.x + (c.x - p.x) * alpha,
                p.y + (c.y - p.y) * alpha,
                s.glyph,
            );
        }
    }
};

const Systems = struct { move: MoveSystem };
const RenderSystems = struct { sprites: SpritePass = .{} };
const RenderWorld = ecs.WorldWithRender(Stores, Systems, RenderSystems);

pub fn main() !void {
    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_alloc.deinit();
    const allocator = safe_alloc.allocator();

    var platform = Platform.init();

    var world: RenderWorld = undefined;
    world.init(allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.stores.pos.insert(e.id, .{ .x = 0, .y = 1 });
    try world.stores.sprite.insert(e.id, .{ .glyph = 'A' });

    try world.tick(0.5);
    const alpha: f32 = 0.5;
    var frame = platform.beginFrame();
    world.render(&frame, alpha);
    platform.present();
    world.advanceRingBuffers();

    const p = world.getComponent(e, &world.stores.pos).?;
    std.debug.assert(p.x == 5 and p.y == 1);
    std.debug.assert(platform.presented == 1);
    std.debug.assert(platform.count == 1);
    // previous (0, 1) → current (5, 1) at alpha 0.5
    std.debug.assert(platform.sprites[0].x == 2.5);
    std.debug.assert(platform.sprites[0].y == 1);
    std.debug.assert(platform.sprites[0].glyph == 'A');
    std.debug.print("drew glyph {c} at ({d:.1}, {d:.1})\n", .{
        platform.sprites[0].glyph,
        platform.sprites[0].x,
        platform.sprites[0].y,
    });
}
