const std = @import("std");
const builtin = @import("builtin");
const SparseSet = @import("store/sparse_set.zig").SparseSet;
const Singleton = @import("store/singleton.zig").Singleton;
const StoreKind = @import("store/store_kind.zig").StoreKind;
const constants = @import("entity/constants.zig");
const EntityIdType = constants.EntityIdType;
const GenerationType = constants.GenerationType;
pub const EntityRef = constants.EntityRef;
const query_mod = @import("query/query.zig");
const group_mod = @import("group/group.zig");

// World(Stores, Systems) — empty Groups, empty RenderSystems.
// WorldWithGroups(Stores, Systems, Groups) — full-owning groups.
// WorldWithRender(Stores, Systems, RenderSystems) — render systems, no groups.
// WorldWithGroupsAndRender(Stores, Systems, Groups, RenderSystems) — both.
//
// Zig has no default type parameters. `Empty` is the shared zero-field
// struct for "no groups" and "no render systems".
//
//   Stores        - struct whose fields are component stores (SparseSet(T),
//                   Singleton(T), or helper stores like CommandQueues / InputState).
//   Systems       - struct whose fields are concrete system instances.
//   Groups        - struct of FullOwning(.{ .field, ... }) markers.
//   RenderSystems - struct whose fields are concrete render-system instances.
//                   Fully known at comptime; no vtables, no allocator.
//
// Startup (in-place — systems take refs into self.stores):
//
//   var world: MyWorld = undefined;
//   world.init(allocator);  // stores + wireGroupHooks + system init
//   defer world.deinit();
//
// Do not copy World after init.
//
// Systems declare concrete `*SparseSet(T)` / `*const SparseSet(T)` and
// `*Singleton(T)` / `*const Singleton(T)` pointers directly and bind them in
// `init(self, world)`. Full-owning groups bind via `world.groupView(.movers)`.

/// Shared zero-field struct. Pass this wherever a world has no groups or no
/// render systems. Each anonymous `struct {}` would be a distinct type.
pub const Empty = struct {};

pub fn World(
    comptime Stores: type,
    comptime Systems: type,
) type {
    return WorldWithGroups(Stores, Systems, Empty);
}

pub fn WorldWithGroups(
    comptime Stores: type,
    comptime Systems: type,
    comptime Groups: type,
) type {
    return makeWorld(Stores, Systems, Groups, Empty);
}

pub fn WorldWithRender(
    comptime Stores: type,
    comptime Systems: type,
    comptime RenderSystems: type,
) type {
    return makeWorld(Stores, Systems, Empty, RenderSystems);
}

pub fn WorldWithGroupsAndRender(
    comptime Stores: type,
    comptime Systems: type,
    comptime Groups: type,
    comptime RenderSystems: type,
) type {
    return makeWorld(Stores, Systems, Groups, RenderSystems);
}

fn makeWorld(
    comptime Stores: type,
    comptime Systems: type,
    comptime Groups: type,
    comptime RenderSystems: type,
) type {
    comptime group_mod.validateGroups(Stores, Groups);
    if (@typeInfo(RenderSystems) != .@"struct") @compileError("RenderSystems must be a struct");

    const stores_info = @typeInfo(Stores).@"struct";
    const sys_info = @typeInfo(Systems).@"struct";
    const render_info = @typeInfo(RenderSystems).@"struct";
    const Runtime = group_mod.GroupRuntime(Stores, Groups);

    return struct {
        const Self = @This();
        pub const GroupsType = Groups;
        pub const StoresType = Stores;

        stores: Stores,
        systems: Systems,
        render_systems: RenderSystems,
        groups: Runtime,
        allocator: std.mem.Allocator,
        next_entity: EntityIdType,
        recycled: std.ArrayList(EntityIdType),
        // Per-id generation counter. Index aligns with entity id.
        // Length grows monotonically with `next_entity`. Bumped on
        // destroyEntity to invalidate any pre-capture EntityRef.
        generations: std.ArrayList(GenerationType),

        // Construct stores into this live Self, then bind hooks + system
        // pointers. Do not copy World after init.
        pub fn init(self: *Self, allocator: std.mem.Allocator) void {
            var stores: Stores = undefined;
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                @field(stores, fname) = initStoreField(FType, allocator);
            }
            var systems: Systems = undefined;
            inline for (sys_info.field_names) |fname| {
                @field(systems, fname) = .{};
            }
            var render_systems: RenderSystems = undefined;
            inline for (render_info.field_names) |fname| {
                @field(render_systems, fname) = .{};
            }
            self.* = .{
                .allocator = allocator,
                .stores = stores,
                .systems = systems,
                .render_systems = render_systems,
                .groups = .{},
                .next_entity = 0,
                .recycled = .empty,
                .generations = .empty,
            };
            self.bind();
        }

        fn initStoreField(comptime FType: type, allocator: std.mem.Allocator) FType {
            if (comptime @hasDecl(FType, "store_kind")) {
                return switch (FType.store_kind) {
                    .entity_store => FType.empty,
                    .singleton => FType.init(allocator),
                };
            }
            if (comptime @hasDecl(FType, "init")) {
                return FType.init(allocator);
            }
            if (comptime @hasDecl(FType, "empty")) {
                return FType.empty;
            }
            return .{};
        }

        fn deinitStoreField(comptime FType: type, field_ptr: *FType, allocator: std.mem.Allocator) void {
            if (comptime @hasDecl(FType, "deinit")) {
                const param_types = @typeInfo(@TypeOf(FType.deinit)).@"fn".param_types;
                if (comptime param_types.len == 2) {
                    field_ptr.deinit(allocator);
                } else if (comptime param_types.len == 1) {
                    field_ptr.deinit();
                } else {
                    @compileError("Unsupported deinit signature on store type " ++ @typeName(FType));
                }
            }
        }

        // Bind group hooks + system store pointers to self.stores. Only after
        // self.* is the caller's live World (no further moves).
        fn bind(self: *Self) void {
            self.groups.stores = &self.stores;
            self.groups.wireHooks();
            inline for (sys_info.field_names, sys_info.field_types) |fname, FType| {
                if (@hasDecl(FType, "init")) {
                    @field(self.systems, fname).init(self);
                }
            }
            inline for (render_info.field_names, render_info.field_types) |fname, FType| {
                if (@hasDecl(FType, "init")) {
                    @field(self.render_systems, fname).init(self);
                }
            }
        }

        /// View over a declared full-owning group, addressed by Groups field name.
        pub fn groupView(self: *Self, comptime group: anytype) group_mod.FullOwningGroup(Stores, Groups, group) {
            const name = @tagName(group);
            const gi = comptime group_mod.findGroupIndexByName(Groups, name) orelse {
                @compileError("groupView: unknown group '" ++ name ++ "'");
            };
            return .{
                .stores = &self.stores,
                .size_ptr = self.groups.groupSizePtr(gi),
            };
        }

        /// Clear every owned store of a named group and reset its size to 0.
        /// Safe alternative to SparseSet.clearRetainingCapacity on a hooked store.
        pub fn clearGroup(self: *Self, comptime group_name: anytype) void {
            const name = @tagName(group_name);
            const g_names = @typeInfo(Groups).@"struct".field_names;
            inline for (g_names, 0..) |gname, gi| {
                if (comptime std.mem.eql(u8, gname, name)) {
                    self.groups.clearGroupByIndex(gi);
                    return;
                }
            }
            @compileError("clearGroup: unknown group name '" ++ name ++ "'");
        }

        pub fn deinit(self: *Self) void {
            self.recycled.deinit(self.allocator);
            self.generations.deinit(self.allocator);
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                deinitStoreField(FType, &@field(self.stores, fname), self.allocator);
            }
        }

        // Rotate buffers on any specialized store that declares `advance`.
        // Stores without an `advance` method are skipped at comptime.
        pub fn advanceRingBuffers(self: *Self) void {
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime @hasDecl(FType, "advance")) {
                    @field(self.stores, fname).advance();
                }
            }
        }

        // Call each system's update(dt) in declaration order, then clear
        // tick-scoped command queues.
        pub fn tick(self: *Self, dt: f32) !void {
            inline for (sys_info.field_names) |fname| {
                @field(self.systems, fname).update(dt);
            }
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime @hasDecl(FType, "clearTickScoped")) {
                    @field(self.stores, fname).clearTickScoped();
                }
            }
        }

        // Call each render system's render(frame, alpha) in declaration order.
        pub fn render(self: *Self, frame: anytype, alpha: f32) void {
            if (render_info.field_names.len == 0) return;
            inline for (render_info.field_names) |fname| {
                @field(self.render_systems, fname).render(frame, alpha);
            }
        }

        // Allocate a new entity, reusing recycled ids when available.
        pub fn createEntity(self: *Self) !EntityRef {
            if (self.recycled.items.len > 0) {
                const id = self.recycled.pop().?;
                return .{ .id = id, .gen = self.generations.items[id] };
            }
            if (self.next_entity >= std.math.maxInt(EntityIdType)) return error.TooManyEntities;
            const id = self.next_entity;
            self.next_entity += 1;
            try self.generations.append(self.allocator, 0);
            return .{ .id = id, .gen = 0 };
        }

        // Atomic destroy: clear components, bump generation, recycle id.
        // No-op for refs that are already stale (double-destroy is safe).
        pub fn destroyEntity(self: *Self, ref: EntityRef) !void {
            if (!self.isAlive(ref)) return;
            self.clearEntityComponents(ref.id);
            self.generations.items[ref.id] +%= 1;
            try self.recycled.append(self.allocator, ref.id);
        }

        pub fn isAlive(self: *const Self, ref: EntityRef) bool {
            if (ref.id >= self.generations.items.len) return false;
            return self.generations.items[ref.id] == ref.gen;
        }

        pub fn deref(self: *const Self, ref: EntityRef) ?EntityIdType {
            return if (self.isAlive(ref)) ref.id else null;
        }

        // Stale-checked component lookup preserving receiver constness.
        pub fn getComponent(
            self: *const Self,
            ref: EntityRef,
            store: anytype,
        ) @TypeOf(constants.getComponent(&self.generations, ref, store)) {
            return constants.getComponent(&self.generations, ref, store);
        }

        // Stale-checked component insert using World's allocator.
        pub fn addComponent(
            self: *Self,
            ref: EntityRef,
            store: anytype,
            value: @typeInfo(@TypeOf(store)).pointer.child.Elem,
        ) !void {
            if (!self.isAlive(ref)) return error.StaleEntity;
            try store.insert(self.allocator, ref.id, value);
        }

        // Stale-checked component removal (no-op if ref is stale).
        pub fn removeComponent(
            self: *Self,
            ref: EntityRef,
            store: anytype,
        ) void {
            if (!self.isAlive(ref)) return;
            _ = store.remove(ref.id);
        }

        // Remove the entity from every declared entity store (`store_kind == .entity_store`).
        // Singletons and helper stores are never swept, even if they define a `remove` method.
        pub fn clearEntityComponents(self: *Self, id: EntityIdType) void {
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime @hasDecl(FType, "store_kind") and FType.store_kind == StoreKind.entity_store) {
                    _ = @field(self.stores, fname).remove(id);
                }
            }
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

const Health = i32;
const Speed = f32;
const Armor = bool;

const TrackingSystem = struct {
    call_count: usize = 0,
    last_dt: f32 = 0,

    pub fn update(self: *TrackingSystem, dt: f32) void {
        self.call_count += 1;
        self.last_dt = dt;
    }
};

const TestComponentsStores = struct {
    health: SparseSet(Health),
    speed: SparseSet(Speed),
    armor: SparseSet(Armor),
};
const TestSystems = struct { tracker: TrackingSystem };
const TestWorld = World(TestComponentsStores, TestSystems);

test "World - tick calls each system with the correct dt" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try world.tick(0.016);
    try world.tick(0.033);

    try testing.expectEqual(@as(usize, 2), world.systems.tracker.call_count);
    try testing.expectEqual(@as(f32, 0.033), world.systems.tracker.last_dt);
}

test "World - system writes to store, visible after tick" {
    const DoubleHealthSystem = struct {
        health: *SparseSet(Health) = undefined,
        pub fn init(self: *@This(), world: anytype) void {
            self.health = &world.stores.health;
        }
        pub fn update(self: *@This(), dt: f32) void {
            _ = dt;
            for (self.health.valuesMut()) |*v| v.* *= 2;
        }
    };
    const Systems = struct { doubler: DoubleHealthSystem };
    const W = World(TestComponentsStores, Systems);

    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try world.stores.health.insert(world.allocator, 1, 10);
    try world.stores.health.insert(world.allocator, 2, 20);

    try world.tick(0.016);

    try testing.expectEqual(@as(Health, 20), world.stores.health.get(1).?.*);
    try testing.expectEqual(@as(Health, 40), world.stores.health.get(2).?.*);
}

test "World - system ordering: earlier system writes are visible to later system" {
    const AddOneSystem = struct {
        health: *SparseSet(Health) = undefined,
        pub fn init(self: *@This(), world: anytype) void {
            self.health = &world.stores.health;
        }
        pub fn update(self: *@This(), dt: f32) void {
            _ = dt;
            for (self.health.valuesMut()) |*v| v.* += 1;
        }
    };
    const MulTenSystem = struct {
        health: *SparseSet(Health) = undefined,
        pub fn init(self: *@This(), world: anytype) void {
            self.health = &world.stores.health;
        }
        pub fn update(self: *@This(), dt: f32) void {
            _ = dt;
            for (self.health.valuesMut()) |*v| v.* *= 10;
        }
    };

    const Stores = struct { health: SparseSet(Health) };
    const Systems = struct { add_one: AddOneSystem, mul_ten: MulTenSystem };
    const W = World(Stores, Systems);

    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try world.stores.health.insert(world.allocator, 1, 5);
    try world.tick(0);

    try testing.expectEqual(@as(Health, 60), world.stores.health.get(1).?.*);
}

test "World - createEntity returns sequential IDs at generation 0" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();

    try testing.expectEqual(@as(EntityIdType, 0), e0.id);
    try testing.expectEqual(@as(EntityIdType, 1), e1.id);
    try testing.expectEqual(@as(EntityIdType, 2), e2.id);
    try testing.expectEqual(@as(GenerationType, 0), e0.gen);
    try testing.expectEqual(@as(GenerationType, 0), e1.gen);
    try testing.expectEqual(@as(GenerationType, 0), e2.gen);
}

test "World - destroyEntity recycles id and bumps generation" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    _ = try world.createEntity();

    try world.destroyEntity(e0);
    const recycled = try world.createEntity();

    try testing.expectEqual(e0.id, recycled.id);
    try testing.expect(recycled.gen != e0.gen);
}

test "World - isAlive: fresh ref true, post-destroy false" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try testing.expect(world.isAlive(e));

    try world.destroyEntity(e);
    try testing.expect(!world.isAlive(e));
}

test "World - isAlive: out-of-range id is false" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const stale: EntityRef = .{ .id = 999, .gen = 0 };
    try testing.expect(!world.isAlive(stale));
}

test "World - destroyEntity is idempotent on stale ref" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.destroyEntity(e);
    try world.destroyEntity(e);
}

test "World - destroyEntity clears components atomically" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.health, 100);
    try world.addComponent(e, &world.stores.speed, 2.5);

    try world.destroyEntity(e);
    try testing.expect(!world.stores.health.contains(e.id));
    try testing.expect(!world.stores.speed.contains(e.id));
}

test "World - addComponent and removeComponent enforce EntityRef liveness" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    try world.addComponent(e0, &world.stores.health, 50);
    try testing.expectEqual(@as(Health, 50), world.getComponent(e0, &world.stores.health).?.*);

    try world.destroyEntity(e0);

    // Stale ref rejected on addComponent
    try testing.expectError(error.StaleEntity, world.addComponent(e0, &world.stores.health, 75));
    try testing.expect(!world.stores.health.contains(e0.id));

    // Recycle slot into e1, add component to e1, then attempt stale removeComponent with e0
    const e1 = try world.createEntity();
    try testing.expectEqual(e0.id, e1.id);
    try world.addComponent(e1, &world.stores.health, 80);

    world.removeComponent(e0, &world.stores.health); // stale ref -> must NOT remove e1's component
    try testing.expectEqual(@as(Health, 80), world.getComponent(e1, &world.stores.health).?.*);

    // Live removeComponent removes e1's component
    world.removeComponent(e1, &world.stores.health);
    try testing.expect(world.getComponent(e1, &world.stores.health) == null);
}

test "World - Singleton with remove(u32) method is NOT invoked on destroyEntity" {
    const Wallet = struct {
        gold: u32 = 100,
        remove_calls: usize = 0,

        pub fn remove(self: *@This(), coins: u32) void {
            self.remove_calls += 1;
            self.gold -|= coins;
        }
    };

    const Stores = struct {
        health: SparseSet(Health),
        wallet: Singleton(Wallet),
    };
    const W = World(Stores, Empty);
    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try world.addComponent(e1, &world.stores.health, 10);

    try world.destroyEntity(e0);
    try world.destroyEntity(e1);

    try testing.expect(!world.stores.health.contains(e1.id));
    try testing.expectEqual(@as(usize, 0), world.stores.wallet.get().remove_calls);
    try testing.expectEqual(@as(u32, 100), world.stores.wallet.get().gold);
}

test "World - getComponent returns live value, null for stale ref, preserves constness" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.health, 42);

    const live = world.getComponent(e, &world.stores.health).?;
    try testing.expectEqual(@as(Health, 42), live.*);
    live.* = 64;

    const const_store: *const SparseSet(Health) = &world.stores.health;
    try testing.expectEqual(@as(Health, 64), world.getComponent(e, const_store).?.*);

    try world.destroyEntity(e);
    try testing.expect(world.getComponent(e, &world.stores.health) == null);
}

test "World - recycled id with new generation does not see prior components" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    try world.addComponent(e0, &world.stores.health, 100);
    try world.destroyEntity(e0);

    const e1 = try world.createEntity();
    try testing.expectEqual(e0.id, e1.id);
    try testing.expect(e1.gen != e0.gen);

    try testing.expect(world.getComponent(e0, &world.stores.health) == null);
    try testing.expect(world.getComponent(e1, &world.stores.health) == null);
}

test "World - clearEntityComponents removes from all entity stores (raw id path)" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.health, 100);
    try world.addComponent(e, &world.stores.speed, 2.5);

    world.clearEntityComponents(e.id);

    try testing.expect(!world.stores.health.contains(e.id));
    try testing.expect(!world.stores.speed.contains(e.id));
}

test "query: one-component yields every entity with that component" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 100);
    try world.stores.health.insert(world.allocator, 2, 200);

    var q = query_mod.query(&world.stores, &.{Health});
    var seen: usize = 0;
    var sum: Health = 0;
    while (q.next()) |r| {
        seen += 1;
        try testing.expect(r.entity == 1 or r.entity == 2);
        sum += r.c0.*;
    }
    try testing.expectEqual(@as(usize, 2), seen);
    try testing.expectEqual(@as(Health, 300), sum);
}

test "query: two-component yields only the intersection, with both pointers" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 10);
    try world.stores.speed.insert(world.allocator, 1, 1.5);
    try world.stores.health.insert(world.allocator, 2, 20);

    var q = query_mod.query(&world.stores, &.{ Health, Speed });
    const r = q.next() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(EntityIdType, 1), r.entity);
    try testing.expectEqual(@as(Health, 10), r.c0.*);
    try testing.expectEqual(@as(f32, 1.5), r.c1.*);
    try testing.expect(q.next() == null);
}

test "query: detects structural mutation in runtime-safe builds" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 10);

    var q = query_mod.query(&world.stores, &.{Health});
    try testing.expect(!q.hasStructuralMutation());

    // Value-only update does not trip mutation detection
    try world.stores.health.insert(world.allocator, 1, 20);
    try testing.expect(!q.hasStructuralMutation());

    // Structural insert trips mutation detection in safe builds
    try world.stores.health.insert(world.allocator, 2, 30);
    if (builtin.mode.runtimeSafety()) {
        try testing.expect(q.hasStructuralMutation());
    } else {
        try testing.expect(!q.hasStructuralMutation());
    }
}

test "queryExclude: one include one exclude yields entities lacking exclude" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 100);
    try world.stores.speed.insert(world.allocator, 1, 1.5);
    try world.stores.health.insert(world.allocator, 2, 200);

    var q = query_mod.queryExclude(&world.stores, &.{Health}, &.{Speed});
    const r = q.next() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(EntityIdType, 2), r.entity);
    try testing.expectEqual(@as(Health, 200), r.c0.*);
    try testing.expect(q.next() == null);
}

test "queryExclude: detects structural mutation on excluded store in runtime-safe builds" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 100);

    var q = query_mod.queryExclude(&world.stores, &.{Health}, &.{Speed});
    try testing.expect(!q.hasStructuralMutation());

    try world.stores.speed.insert(world.allocator, 1, 5.0);
    if (builtin.mode.runtimeSafety()) {
        try testing.expect(q.hasStructuralMutation());
    } else {
        try testing.expect(!q.hasStructuralMutation());
    }
}

test "queryExclude: one include two excludes requires entity lacks both" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 10);
    try world.stores.speed.insert(world.allocator, 1, 1.5);
    try world.stores.armor.insert(world.allocator, 1, true);
    try world.stores.health.insert(world.allocator, 2, 20);
    try world.stores.speed.insert(world.allocator, 2, 2.5);
    try world.stores.health.insert(world.allocator, 3, 30);

    var q = query_mod.queryExclude(&world.stores, &.{Health}, &.{ Speed, Armor });
    const r = q.next() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(EntityIdType, 3), r.entity);
    try testing.expectEqual(@as(Health, 30), r.c0.*);
    try testing.expect(q.next() == null);
}

test "queryExclude: empty exclude list yields identical result to query" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 42);
    try world.stores.health.insert(world.allocator, 2, 99);

    var qe = query_mod.queryExclude(&world.stores, &.{Health}, &.{});
    var seen: usize = 0;
    while (qe.next()) |r| {
        seen += 1;
        try testing.expect(r.entity == 1 or r.entity == 2);
    }
    try testing.expectEqual(@as(usize, 2), seen);

    var q = query_mod.query(&world.stores, &.{Health});
    seen = 0;
    while (q.next()) |_| {
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 2), seen);
}

test "queryExclude: all included entities filtered by exclude yields empty result" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 100);
    try world.stores.speed.insert(world.allocator, 1, 1.5);
    try world.stores.health.insert(world.allocator, 2, 200);
    try world.stores.speed.insert(world.allocator, 2, 2.5);

    var q = query_mod.queryExclude(&world.stores, &.{Health}, &.{Speed});
    try testing.expect(q.next() == null);
}

test "query: empty world yields null immediately" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    var q = query_mod.query(&world.stores, &.{Health});
    try testing.expect(q.next() == null);
}

test "query: components in non-declaration order map correctly" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 42);
    try world.stores.speed.insert(world.allocator, 1, 2.5);

    var q = query_mod.query(&world.stores, &.{ Speed, Health });
    const r = q.next() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(EntityIdType, 1), r.entity);
    try testing.expectEqual(@as(f32, 2.5), r.c0.*);
    try testing.expectEqual(@as(Health, 42), r.c1.*);
    try testing.expect(q.next() == null);
}

test "query: smallest-set chosen as driver" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try world.stores.health.insert(world.allocator, 1, 1);
    try world.stores.health.insert(world.allocator, 2, 2);
    try world.stores.health.insert(world.allocator, 3, 3);
    try world.stores.health.insert(world.allocator, 4, 4);
    try world.stores.speed.insert(world.allocator, 3, 9.0);

    var q = query_mod.query(&world.stores, &.{ Health, Speed });
    const r = q.next() orelse return error.TestUnexpectedNull;
    try testing.expectEqual(@as(EntityIdType, 3), r.entity);
    try testing.expectEqual(@as(Health, 3), r.c0.*);
    try testing.expectEqual(@as(f32, 9.0), r.c1.*);
    try testing.expect(q.next() == null);
}

// ====================================================================
// Full-owning group tests (WorldWithGroups)
// ====================================================================

const FullOwning = group_mod.FullOwning;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };

const GroupStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    orphan: SparseSet(i32),
};

const MoverGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
};

const EmptySystems = struct {};

const GroupWorld = WorldWithGroups(GroupStores, EmptySystems, MoverGroups);
const EmptyGroupWorld = World(GroupStores, EmptySystems);

fn assertPrefixAligned(world: *GroupWorld, expect_size: usize) !void {
    const view = world.groupView(.movers);
    try testing.expectEqual(expect_size, view.size());
    const g = view.groupSlice();
    try testing.expectEqual(expect_size, g.entities.len);
    try testing.expectEqual(expect_size, g.pos.len);
    try testing.expectEqual(expect_size, g.vel.len);
    for (0..expect_size) |i| {
        try testing.expectEqual(g.entities[i], world.stores.pos.entities()[i]);
        try testing.expectEqual(g.entities[i], world.stores.vel.entities()[i]);
    }
}

test "group: empty Groups world leaves hooks null and dense insert order unchanged" {
    var world: EmptyGroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try testing.expect(world.stores.pos.group_hook == null);
    try testing.expect(world.stores.vel.group_hook == null);

    try world.stores.pos.insert(world.allocator, 1, .{ .x = 1, .y = 0 });
    try world.stores.pos.insert(world.allocator, 2, .{ .x = 2, .y = 0 });
    try world.stores.pos.insert(world.allocator, 3, .{ .x = 3, .y = 0 });
    try testing.expectEqual(@as(EntityIdType, 1), world.stores.pos.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 2), world.stores.pos.entities()[1]);
    try testing.expectEqual(@as(EntityIdType, 3), world.stores.pos.entities()[2]);

    _ = world.stores.pos.remove(1);
    try testing.expectEqual(@as(EntityIdType, 3), world.stores.pos.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 2), world.stores.pos.entities()[1]);
}

test "group: insert A then B packs; insert only A stays size 0" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try testing.expect(world.stores.pos.group_hook != null);
    try testing.expect(world.stores.vel.group_hook != null);
    try testing.expect(world.stores.orphan.group_hook == null);

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.pos, .{ .x = 1, .y = 2 });
    try assertPrefixAligned(&world, 0);

    try world.addComponent(e, &world.stores.vel, .{ .dx = 3, .dy = 4 });
    try assertPrefixAligned(&world, 1);
    try testing.expectEqual(e.id, world.groupView(.movers).groupSlice().entities[0]);
}

test "group: insert B then A packs the same" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.vel, .{ .dx = 1, .dy = 0 });
    try assertPrefixAligned(&world, 0);
    try world.addComponent(e, &world.stores.pos, .{ .x = 5, .y = 6 });
    try assertPrefixAligned(&world, 1);
    try testing.expectEqual(e.id, world.stores.pos.entities()[0]);
    try testing.expectEqual(e.id, world.stores.vel.entities()[0]);
}

test "group: value update on member does not change size or order" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try world.addComponent(e0, &world.stores.pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e0, &world.stores.vel, .{ .dx = 0, .dy = 0 });
    try world.addComponent(e1, &world.stores.pos, .{ .x = 1, .y = 1 });
    try world.addComponent(e1, &world.stores.vel, .{ .dx = 1, .dy = 1 });
    try assertPrefixAligned(&world, 2);

    const before0 = world.stores.pos.entities()[0];
    const before1 = world.stores.pos.entities()[1];
    try world.addComponent(e0, &world.stores.pos, .{ .x = 99, .y = 99 });
    try assertPrefixAligned(&world, 2);
    try testing.expectEqual(before0, world.stores.pos.entities()[0]);
    try testing.expectEqual(before1, world.stores.pos.entities()[1]);
    try testing.expectEqual(@as(f32, 99), world.stores.pos.get(e0.id).?.x);
}

test "group: remove one owned component unpacks; sibling remains outside prefix" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.pos, .{ .x = 1, .y = 0 });
    try world.addComponent(e, &world.stores.vel, .{ .dx = 2, .dy = 0 });
    try assertPrefixAligned(&world, 1);

    world.removeComponent(e, &world.stores.pos);
    try assertPrefixAligned(&world, 0);
    try testing.expect(!world.stores.pos.contains(e.id));
    try testing.expect(world.stores.vel.contains(e.id));
    try testing.expectEqual(@as(usize, 1), world.stores.vel.count());
}

test "group: two complete members aligned; third incomplete stays outside" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();

    try world.addComponent(e0, &world.stores.pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e0, &world.stores.vel, .{ .dx = 0, .dy = 0 });
    try world.addComponent(e1, &world.stores.pos, .{ .x = 1, .y = 1 });
    try world.addComponent(e1, &world.stores.vel, .{ .dx = 1, .dy = 1 });
    try world.addComponent(e2, &world.stores.pos, .{ .x = 2, .y = 2 });
    try assertPrefixAligned(&world, 2);
    try testing.expectEqual(@as(usize, 3), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 2), world.stores.vel.count());
    const ents = world.groupView(.movers).groupSlice().entities;
    try testing.expect(ents[0] != e2.id and ents[1] != e2.id);
}

test "group: unpack member at index 0 when size>1 moves partner on all stores" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();
    try world.addComponent(e0, &world.stores.pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e0, &world.stores.vel, .{ .dx = 0, .dy = 0 });
    try world.addComponent(e1, &world.stores.pos, .{ .x = 1, .y = 1 });
    try world.addComponent(e1, &world.stores.vel, .{ .dx = 1, .dy = 1 });
    try world.addComponent(e2, &world.stores.pos, .{ .x = 2, .y = 2 });
    try world.addComponent(e2, &world.stores.vel, .{ .dx = 2, .dy = 2 });
    try assertPrefixAligned(&world, 3);

    world.removeComponent(e0, &world.stores.pos);
    try assertPrefixAligned(&world, 2);
    try testing.expect(!world.stores.pos.contains(e0.id));
    try testing.expect(world.stores.vel.contains(e0.id));
    try testing.expect(world.stores.pos.contains(e1.id));
    try testing.expect(world.stores.pos.contains(e2.id));
    try testing.expect(world.stores.vel.contains(e1.id));
    try testing.expect(world.stores.vel.contains(e2.id));

    const ents = world.groupView(.movers).groupSlice().entities;
    try testing.expectEqual(@as(usize, 2), ents.len);
    for (ents) |id| {
        try testing.expect(id == e1.id or id == e2.id);
    }
}

test "group: destroyEntity mid-membership fixes size; no ghost ids in prefix" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try world.addComponent(e0, &world.stores.pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e0, &world.stores.vel, .{ .dx = 0, .dy = 0 });
    try world.addComponent(e1, &world.stores.pos, .{ .x = 1, .y = 1 });
    try world.addComponent(e1, &world.stores.vel, .{ .dx = 1, .dy = 1 });
    try assertPrefixAligned(&world, 2);

    try world.destroyEntity(e0);
    try assertPrefixAligned(&world, 1);
    try testing.expect(!world.stores.pos.contains(e0.id));
    try testing.expect(!world.stores.vel.contains(e0.id));
    try testing.expectEqual(e1.id, world.groupView(.movers).groupSlice().entities[0]);
}

test "group: system-shaped bind iterates and mutates via groupSlice" {
    const MoveSystem = struct {
        movers: group_mod.FullOwningGroup(GroupStores, MoverGroups, .movers) = undefined,
        pub fn init(self: *@This(), world: anytype) void {
            self.movers = world.groupView(.movers);
        }
        pub fn update(self: *@This(), dt: f32) void {
            const g = self.movers.groupSlice();
            for (g.pos, g.vel) |*p, *v| {
                p.x += v.dx * dt;
                p.y += v.dy * dt;
            }
        }
    };
    const Systems = struct { move: MoveSystem };
    const W = WorldWithGroups(GroupStores, Systems, MoverGroups);

    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e, &world.stores.vel, .{ .dx = 10, .dy = 20 });
    try world.tick(0.5);
    try testing.expectEqual(@as(f32, 5), world.stores.pos.get(e.id).?.x);
    try testing.expectEqual(@as(f32, 10), world.stores.pos.get(e.id).?.y);
}

test "group: re-derive slices after dense reallocation" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    var ids: [64]EntityIdType = undefined;
    for (0..64) |i| {
        const e = try world.createEntity();
        ids[i] = e.id;
        try world.addComponent(e, &world.stores.pos, .{ .x = @floatFromInt(i), .y = 0 });
        try world.addComponent(e, &world.stores.vel, .{ .dx = 1, .dy = 0 });
    }
    try assertPrefixAligned(&world, 64);

    const view = world.groupView(.movers);
    const g = view.groupSlice();
    try testing.expectEqual(@as(usize, 64), view.size());
    try testing.expectEqual(@as(usize, 64), g.pos.len);
    try testing.expectEqual(@as(usize, 64), g.vel.len);
    try testing.expectEqual(@as(usize, 64), g.entities.len);
    try testing.expectEqual(@as(f32, 0), g.pos[0].x);
    var found63 = false;
    for (g.entities, g.pos) |eid, p| {
        if (eid == ids[63]) {
            try testing.expectEqual(@as(f32, 63), p.x);
            found63 = true;
        }
    }
    try testing.expect(found63);
}

test "group: pack thrash keeps size and prefix entity ids aligned" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    var entities: [16]EntityRef = undefined;
    for (0..16) |i| {
        entities[i] = try world.createEntity();
        try world.addComponent(entities[i], &world.stores.pos, .{ .x = @floatFromInt(i), .y = 0 });
        try world.addComponent(entities[i], &world.stores.vel, .{ .dx = 1, .dy = 0 });
    }
    try assertPrefixAligned(&world, 16);

    var round: usize = 0;
    while (round < 8) : (round += 1) {
        for (0..16) |i| {
            if (i % 2 == 0) {
                world.removeComponent(entities[i], &world.stores.vel);
            }
        }
        try assertPrefixAligned(&world, 8);
        for (0..16) |i| {
            if (i % 2 == 0) {
                try world.addComponent(entities[i], &world.stores.vel, .{ .dx = 2, .dy = 0 });
            }
        }
        try assertPrefixAligned(&world, 16);
    }
}

test "group: clearGroup resets size and clears owned stores" {
    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.pos, .{ .x = 1, .y = 0 });
    try world.addComponent(e, &world.stores.vel, .{ .dx = 1, .dy = 0 });
    try world.addComponent(e, &world.stores.orphan, 42);
    try assertPrefixAligned(&world, 1);

    world.clearGroup(.movers);
    try assertPrefixAligned(&world, 0);
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), world.stores.vel.count());
    try testing.expect(world.stores.orphan.contains(e.id));
}

test "group: OOM on second component insert leaves size 0" {
    const FailAlloc = struct {
        fn alloc(_: *anyopaque, _: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
            return null;
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
        const vtable = std.mem.Allocator.VTable{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };
        fn allocator() std.mem.Allocator {
            return .{ .ptr = undefined, .vtable = &vtable };
        }
    };

    var world: GroupWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.pos, .{ .x = 1, .y = 0 });
    try assertPrefixAligned(&world, 0);

    const insert_result = world.stores.vel.insert(FailAlloc.allocator(), e.id, .{ .dx = 1, .dy = 0 });
    try testing.expectError(error.OutOfMemory, insert_result);
    try assertPrefixAligned(&world, 0);
    try testing.expect(world.stores.pos.contains(e.id));
    try testing.expect(!world.stores.vel.contains(e.id));
}

test "group: World two-arg form is empty Groups (existing call sites)" {
    var world: World(GroupStores, EmptySystems) = undefined;
    world.init(testing.allocator);
    defer world.deinit();
    try testing.expect(world.stores.pos.group_hook == null);
    try testing.expect(world.stores.vel.group_hook == null);
    try world.stores.pos.insert(world.allocator, 1, .{ .x = 1, .y = 0 });
    try testing.expectEqual(@as(usize, 1), world.stores.pos.count());
}

test "World.advanceRingBuffers calls advance on stores that declare it" {
    const MockBuffered = struct {
        advances: usize = 0,
        pub fn advance(self: *@This()) void {
            self.advances += 1;
        }
    };
    const Stores = struct {
        buffered: MockBuffered,
        plain: SparseSet(i32),
    };
    const W = World(Stores, Empty);
    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.plain, 9);

    world.advanceRingBuffers();
    try testing.expectEqual(@as(usize, 1), world.stores.buffered.advances);
    try testing.expectEqual(@as(i32, 9), world.stores.plain.get(e.id).?.*);
}

test "render: Empty render systems leave tick as the only walk" {
    var world: TestWorld = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try world.tick(0.016);
    world.render(.{}, 0);

    try testing.expectEqual(@as(usize, 1), world.systems.tracker.call_count);
    try testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(world.render_systems)));
}

test "render: declaration order, init, and post-tick store values" {
    const Bump = struct {
        store: *SparseSet(i32) = undefined,
        id: EntityIdType = 0,

        pub fn init(self: *@This(), world: anytype) void {
            self.store = &world.stores.health;
        }

        pub fn update(self: *@This(), _: f32) void {
            self.store.getMut(self.id).?.* += 1;
        }
    };

    const Marks = struct {
        items: [2]u8 = .{ 0, 0 },
        len: usize = 0,
    };

    const First = struct {
        bound: bool = false,
        seen: i32 = 0,
        store: *const SparseSet(i32) = undefined,
        id: EntityIdType = 0,

        pub fn init(self: *@This(), world: anytype) void {
            self.store = &world.stores.health;
            self.bound = true;
        }

        pub fn render(self: *@This(), marks: anytype, alpha: f32) void {
            _ = alpha;
            self.seen = self.store.get(self.id).?.*;
            marks.items[marks.len] = 1;
            marks.len += 1;
        }
    };

    const Second = struct {
        calls: usize = 0,
        alpha: f32 = 0,

        pub fn render(self: *@This(), marks: anytype, alpha: f32) void {
            self.calls += 1;
            self.alpha = alpha;
            marks.items[marks.len] = 2;
            marks.len += 1;
        }
    };

    const Systems = struct { bump: Bump = .{} };
    const RenderSystems = struct {
        first: First = .{},
        second: Second = .{},
    };
    const W = WorldWithRender(TestComponentsStores, Systems, RenderSystems);

    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    try testing.expect(world.render_systems.first.bound);

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.health, 10);
    world.systems.bump.id = e.id;
    world.render_systems.first.id = e.id;

    try world.tick(0.016);
    try testing.expectEqual(@as(usize, 0), world.render_systems.second.calls);
    var marks = Marks{};
    world.render(&marks, 0.25);

    try testing.expectEqual(@as(u8, 1), marks.items[0]);
    try testing.expectEqual(@as(u8, 2), marks.items[1]);
    try testing.expectEqual(@as(usize, 2), marks.len);
    try testing.expectEqual(@as(i32, 11), world.render_systems.first.seen);
    try testing.expectEqual(@as(usize, 1), world.render_systems.second.calls);
    try testing.expectApproxEqAbs(@as(f32, 0.25), world.render_systems.second.alpha, 1e-6);
}

test "render: group view binds on a render system" {
    const Pass = struct {
        view: group_mod.FullOwningGroup(GroupStores, MoverGroups, .movers) = undefined,
        size: usize = 0,

        pub fn init(self: *@This(), world: anytype) void {
            self.view = world.groupView(.movers);
        }

        pub fn render(self: *@This(), frame: anytype, alpha: f32) void {
            _ = frame;
            _ = alpha;
            self.size = self.view.size();
        }
    };
    const RenderSystems = struct { draw: Pass = .{} };
    const W = WorldWithGroupsAndRender(GroupStores, EmptySystems, MoverGroups, RenderSystems);

    var world: W = undefined;
    world.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, &world.stores.pos, .{ .x = 1, .y = 2 });
    try world.addComponent(e, &world.stores.vel, .{ .dx = 3, .dy = 4 });

    world.render(.{}, 1);
    try testing.expectEqual(@as(usize, 1), world.render_systems.draw.size);
}
