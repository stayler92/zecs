//! Gameplay-shaped zecs example: `ecs.Entities` liveness & target dereferencing,
//! subset-typed deferred `Commands` (spawn + destroy), `EventQueue` handoff
//! across stages, ABA-safe generation recycling, and `World.clearEntities()`.
const std = @import("std");
const ecs = @import("ecs");

const Health = struct { hp: i32 };
const Target = struct { ref: ecs.EntityRef };
const Loot = struct { gold: u32 };
const Enemy = struct {};

const DeathEvent = struct {
    victim: ecs.EntityRef,
    gold: u32,
};

const CombatStats = struct {
    attacks_landed: usize = 0,
    stale_targets_skipped: usize = 0,
    deaths: usize = 0,
};

/// Narrow subset of stores needed by `LootDropSystem`'s deferred `Commands`.
const LootStores = struct {
    loot: ecs.SparseSet(Loot),
};

const Stores = struct {
    health: ecs.SparseSet(Health),
    target: ecs.SparseSet(Target),
    loot: ecs.SparseSet(Loot),
    enemy: ecs.SparseSet(Enemy),
    death_events: ecs.Singleton(ecs.EventQueue(DeathEvent)),
    stats: ecs.Singleton(CombatStats),
};

const CombatWorld = ecs.World(.{ .stores = Stores });

const CombatCtx = struct {
    damage: i32,
};

/// Resolves stored `EntityRef` targets safely through `ecs.Entities`.
/// Destroyed or recycled targets yield `null` from `entities.deref(ref)` and
/// never alias a newly spawned entity reusing the same slot ID.
const AttackSystem = struct {
    pub fn run(
        ctx: CombatCtx,
        entities: ecs.Entities,
        targets: ecs.Read(Target),
        health: ecs.Write(Health),
        stats: ecs.WriteSingleton(CombatStats),
    ) void {
        for (targets.values()) |t| {
            const target_id = entities.deref(t.ref) orelse {
                stats.getMut().stale_targets_skipped += 1;
                continue;
            };
            if (health.getMut(target_id)) |hp| {
                hp.hp -= ctx.damage;
                stats.getMut().attacks_landed += 1;
            }
        }
    }
};

/// Destroys zero-HP entities via `Commands(Empty)` and emits `DeathEvent`s.
/// Runs after `AttackSystem` automatically because `ConflictGraph` sees the
/// `Write(Health)` -> `Read(Health)` dependency within the `.combat` stage.
const DeathSystem = struct {
    pub fn run(
        entities: ecs.Entities,
        health: ecs.Read(Health),
        enemies: ecs.Read(Enemy),
        stats: ecs.WriteSingleton(CombatStats),
        deaths: ecs.EventWriter(DeathEvent),
        cmds: *ecs.Commands(ecs.Empty),
    ) !void {
        for (health.entities(), health.values()) |eid, hp| {
            if (hp.hp > 0) continue;
            const victim = entities.ref(eid) orelse continue;
            try cmds.destroy(victim);
            stats.getMut().deaths += 1;
            if (enemies.contains(eid)) {
                try deaths.push(.{ .victim = victim, .gold = 25 });
            }
        }
    }
};

/// Runs in `.aftermath` after the `.combat` sync point destroys dead entities.
/// Spawns loot via subset-typed `Commands(LootStores)` — recycling the dead
/// goblin's entity slot with an incremented even generation (`gen = 2`).
const LootDropSystem = struct {
    pub fn run(
        deaths: ecs.EventReader(DeathEvent),
        cmds: *ecs.Commands(LootStores),
    ) !void {
        for (deaths.items()) |ev| {
            const drop = try cmds.spawn();
            try cmds.add(drop, .loot, .{ .gold = ev.gold });
        }
    }
};

const ClearDeathsSystem = struct {
    pub fn run(deaths: ecs.WriteSingleton(ecs.EventQueue(DeathEvent))) void {
        deaths.getMut().clearRetainingCapacity();
    }
};

const CombatSchedule = ecs.Schedule(CombatWorld, CombatCtx, .{
    ecs.stage(.combat, .{ AttackSystem, DeathSystem }),
    ecs.stage(.aftermath, .{ LootDropSystem, ClearDeathsSystem }),
});

pub fn main() !void {
    var safe_alloc: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = safe_alloc.deinit();
    const allocator = safe_alloc.allocator();

    var world = CombatWorld.init(allocator);
    defer world.deinit();

    var sched = try CombatSchedule.init(allocator);
    defer sched.deinit();

    const hero = try world.createEntity();
    const goblin = try world.createEntity();
    try world.addComponent(hero, .target, .{ .ref = goblin });
    try world.addComponent(goblin, .health, .{ .hp = 20 });
    try world.addComponent(goblin, .enemy, .{});

    // Tick 1: hero hits goblin (20 -> 10 HP).
    try sched.runSingleThreaded(&world, .{ .damage = 10 });
    std.debug.assert(world.isAlive(goblin));
    std.debug.assert(world.getComponent(goblin, .health).?.hp == 10);
    std.debug.assert(world.stores.loot.count() == 0);

    // Tick 2: hero finishes goblin (10 -> 0 HP); DeathSystem destroys goblin,
    // and LootDropSystem spawns a Loot entity recycling goblin's slot ID with gen = 2.
    try sched.runSingleThreaded(&world, .{ .damage = 10 });
    std.debug.assert(!world.isAlive(goblin));
    std.debug.assert(world.stores.loot.count() == 1);

    const loot_id = world.stores.loot.entities()[0];
    const loot_ref = world.ref(loot_id).?;
    std.debug.assert(loot_ref.id == goblin.id);
    std.debug.assert(loot_ref.gen == goblin.gen + 2);
    std.debug.assert(world.getComponent(loot_ref, .loot).?.gold == 25);

    // Tick 3: slot is live again as loot, yet hero's stale Target(goblin)
    // still fails `entities.deref` without ABA aliasing.
    try sched.runSingleThreaded(&world, .{ .damage = 10 });
    const stats = world.stores.stats.get().*;
    std.debug.assert(stats.attacks_landed == 2);
    std.debug.assert(stats.deaths == 1);
    std.debug.assert(stats.stale_targets_skipped == 1);

    // Scene reset: invalidate all entities while preserving singletons.
    try world.clearEntities();
    world.clearEventQueues();
    std.debug.assert(!world.isAlive(hero));
    std.debug.assert(!world.isAlive(loot_ref));
    std.debug.assert(world.stores.stats.get().deaths == 1);

    std.debug.print(
        "attacks={d}, deaths={d}, stale_skipped={d}, loot_slot={d} (gen {d} -> {d})\n",
        .{
            stats.attacks_landed,
            stats.deaths,
            stats.stale_targets_skipped,
            loot_ref.id,
            goblin.gen,
            loot_ref.gen,
        },
    );
}
