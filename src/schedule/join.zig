//! Standalone multi-store join iterators over existing `Read`/`Write` views and
//! `*SparseSet` pointers.
//!
//! `join` and `joinExclude` are pure local iteration utilities requiring zero
//! `Schedule` or `ConflictGraph` changes. Inside a scheduled system, declare
//! normal `Read(T)` / `Write(T)` / `ReadField` / `WriteField` parameters and
//! pass them into `ecs.join(.{ ... })` or `ecs.joinExclude(.{ ... }, .{ ... })`.
//!
//! At construction, `JoinIterator` inspects `count()` across all included stores
//! and drives iteration from the store with the fewest entries, grabbing the
//! driver's component directly by dense index (skipping a redundant sparse lookup)
//! and short-circuiting immediately when any included store is empty.
const std = @import("std");
const constants = @import("../entity/constants.zig");
const EntityIdType = constants.EntityIdType;
const StoreKind = @import("../store/store_kind.zig").StoreKind;
const access = @import("access.zig");

const StoreHandleInfo = struct {
    elem: type,
    is_mutable: bool,
};

fn inspectStoreHandle(comptime H: type) ?StoreHandleInfo {
    if (access.isAccessDescriptor(H)) {
        if (H.zecs_access_kind == .read_store) {
            return .{ .elem = H.Elem, .is_mutable = false };
        }
        if (H.zecs_access_kind == .write_store) {
            return .{ .elem = H.Elem, .is_mutable = true };
        }
        return null;
    }

    return switch (@typeInfo(H)) {
        .pointer => |ptr| blk: {
            if (ptr.size != .one) break :blk null;
            switch (@typeInfo(ptr.child)) {
                .@"struct", .@"union", .@"enum", .@"opaque" => {},
                else => break :blk null,
            }
            if (!@hasDecl(ptr.child, "store_kind") or !@hasDecl(ptr.child, "Elem")) {
                break :blk null;
            }
            if (@TypeOf(ptr.child.store_kind) != StoreKind) break :blk null;
            if (ptr.child.store_kind != StoreKind.entity_store) break :blk null;
            break :blk .{
                .elem = ptr.child.Elem,
                .is_mutable = !ptr.attrs.@"const",
            };
        },
        else => null,
    };
}

/// Create a multi-store intersection iterator over the named store handles in
/// `includes`.
///
/// Each field of `includes` must be one of `Read(T)`, `Write(T)`, `ReadField`,
/// `WriteField`, `*SparseSet(T)`, or `*const SparseSet(T)`. Each yielded
/// `Entry` provides `entity: EntityIdType` plus `*Elem` (mutable handles) or
/// `*const Elem` (read-only handles) under the same field names.
pub fn join(includes: anytype) JoinIterator(@TypeOf(includes), @TypeOf(.{})) {
    return JoinIterator(@TypeOf(includes), @TypeOf(.{})).init(includes, .{});
}

/// Create a multi-store intersection iterator over `includes` that skips any
/// entity present in any store handle in the `excludes` tuple.
pub fn joinExclude(includes: anytype, excludes: anytype) JoinIterator(@TypeOf(includes), @TypeOf(excludes)) {
    return JoinIterator(@TypeOf(includes), @TypeOf(excludes)).init(includes, excludes);
}

/// Multi-store intersection iterator with optional exclusion filters and
/// dynamic smallest-store driver selection.
pub fn JoinIterator(comptime Includes: type, comptime Excludes: type) type {
    const inc_ti = @typeInfo(Includes);
    if (inc_ti != .@"struct" or inc_ti.@"struct".is_tuple) {
        @compileError(
            "join/joinExclude expects `includes` to be a non-tuple struct of store handles " ++
                "(e.g. `.{ .pos = pos, .vel = vel }`), got " ++ @typeName(Includes),
        );
    }
    const inc_struct = inc_ti.@"struct";
    const inc_names = inc_struct.field_names;
    const inc_types = inc_struct.field_types;
    const inc_count = inc_names.len;
    if (inc_count == 0) {
        @compileError("join/joinExclude requires at least one store in `includes`");
    }

    const inc_infos: [inc_count]StoreHandleInfo = comptime blk: {
        var out: [inc_count]StoreHandleInfo = undefined;
        for (inc_names, inc_types, 0..) |fname, H, i| {
            if (std.mem.eql(u8, fname, "entity")) {
                @compileError("join/joinExclude: `includes` field name 'entity' is reserved for Entry.entity");
            }
            out[i] = inspectStoreHandle(H) orelse @compileError(
                "join/joinExclude: `includes` field '" ++ fname ++ "' has unsupported handle type " ++
                    @typeName(H) ++ "; expected Read(T), Write(T), ReadField, WriteField, *SparseSet(T), or *const SparseSet(T)",
            );
        }
        break :blk out;
    };

    const exc_ti = @typeInfo(Excludes);
    if (exc_ti != .@"struct" or !exc_ti.@"struct".is_tuple) {
        @compileError(
            "joinExclude expects `excludes` to be a tuple of store handles " ++
                "(e.g. `.{ frozen }` or `.{}`), got " ++ @typeName(Excludes),
        );
    }
    const exc_types = exc_ti.@"struct".field_types;
    const exc_count = exc_types.len;
    comptime {
        for (exc_types, 0..) |H, i| {
            if (inspectStoreHandle(H) == null) {
                @compileError(std.fmt.comptimePrint(
                    "joinExclude: `excludes` element {d} has unsupported handle type {s}; expected Read(T), Write(T), ReadField, WriteField, *SparseSet(T), or *const SparseSet(T)",
                    .{ i, @typeName(H) },
                ));
            }
        }
    }

    const EntryType = comptime blk: {
        var fnames: [inc_count + 1][]const u8 = undefined;
        var ftypes: [inc_count + 1]type = undefined;
        fnames[0] = "entity";
        ftypes[0] = EntityIdType;
        for (inc_names, inc_infos, 0..) |fname, hinfo, i| {
            fnames[i + 1] = fname;
            ftypes[i + 1] = if (hinfo.is_mutable) *hinfo.elem else *const hinfo.elem;
        }
        break :blk @Struct(.auto, null, &fnames, &ftypes, &@splat(.{}));
    };

    return struct {
        const Self = @This();

        /// Yielded item carrying `entity: EntityIdType` plus a `*Elem` or
        /// `*const Elem` pointer for every field in `Includes`.
        pub const Entry = EntryType;

        includes: Includes,
        excludes: Excludes,
        driver_entities: []const EntityIdType,
        driver_idx: usize,
        index: usize,

        pub fn init(includes: Includes, excludes: Excludes) Self {
            var driver_idx: usize = 0;
            var min_count: usize = std.math.maxInt(usize);
            var driver_entities: []const EntityIdType = &.{};

            inline for (inc_names, 0..) |fname, i| {
                const store = @field(includes, fname);
                const c = store.count();
                if (c < min_count) {
                    min_count = c;
                    driver_idx = i;
                    driver_entities = store.entities();
                }
            }

            if (min_count == 0) {
                driver_entities = &.{};
            }

            return .{
                .includes = includes,
                .excludes = excludes,
                .driver_entities = driver_entities,
                .driver_idx = driver_idx,
                .index = 0,
            };
        }

        /// Returns the field index into `Includes` of the smallest store chosen
        /// to drive iteration.
        pub fn driverIndex(self: Self) usize {
            return self.driver_idx;
        }

        /// Advance to the next entity present in every `includes` store and
        /// absent from every `excludes` store, or `null` when exhausted.
        pub fn next(self: *Self) ?Entry {
            outer: while (self.index < self.driver_entities.len) {
                const dense_idx = self.index;
                const eid = self.driver_entities[dense_idx];
                self.index += 1;

                inline for (0..exc_count) |i| {
                    if (self.excludes[i].contains(eid)) {
                        continue :outer;
                    }
                }

                var entry: Entry = undefined;
                entry.entity = eid;

                inline for (inc_names, inc_infos, 0..) |fname, hinfo, i| {
                    const store = @field(self.includes, fname);
                    if (i == self.driver_idx) {
                        if (comptime hinfo.is_mutable) {
                            @field(entry, fname) = &store.valuesMut()[dense_idx];
                        } else {
                            @field(entry, fname) = &store.values()[dense_idx];
                        }
                    } else {
                        if (comptime hinfo.is_mutable) {
                            @field(entry, fname) = store.getMut(eid) orelse continue :outer;
                        } else {
                            @field(entry, fname) = store.get(eid) orelse continue :outer;
                        }
                    }
                }

                return entry;
            }
            return null;
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;
const world_mod = @import("../world.zig");
const schedule_mod = @import("schedule.zig");

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const Health = struct { hp: i32 };
const Mana = struct { mp: i32 };
const Armor = struct { def: u16 };
const Vec2 = struct { x: f32, y: f32 };
const Frozen = struct {};
const Dead = struct {};
const Poisoned = struct {};

test "join - 1-, 2-, 3-, and 5-store joins mixing views and raw SparseSet pointers" {
    var pos: SparseSet(Pos) = .empty;
    defer pos.deinit(testing.allocator);
    var vel: SparseSet(Vel) = .empty;
    defer vel.deinit(testing.allocator);
    var health: SparseSet(Health) = .empty;
    defer health.deinit(testing.allocator);
    var mana: SparseSet(Mana) = .empty;
    defer mana.deinit(testing.allocator);
    var armor: SparseSet(Armor) = .empty;
    defer armor.deinit(testing.allocator);

    // Populate overlapping sets (including driver-only / partial entities to exercise misses):
    // e1: pos, vel, health, mana, armor (in all 5)
    // e2: pos, vel, health (in 1, 2, 3)
    // e3: pos, vel (in 1, 2)
    // e4: pos (in 1)
    // e5: pos, vel, health, mana, armor (in all 5)
    // e6: mana only (miss on pos when mana drives)
    // e7: pos, vel, mana (miss on health when mana drives)
    try pos.insert(testing.allocator, 1, .{ .x = 1, .y = 0 });
    try pos.insert(testing.allocator, 2, .{ .x = 2, .y = 0 });
    try pos.insert(testing.allocator, 3, .{ .x = 3, .y = 0 });
    try pos.insert(testing.allocator, 4, .{ .x = 4, .y = 0 });
    try pos.insert(testing.allocator, 5, .{ .x = 5, .y = 0 });
    try pos.insert(testing.allocator, 7, .{ .x = 7, .y = 0 });

    try vel.insert(testing.allocator, 1, .{ .dx = 10, .dy = 1 });
    try vel.insert(testing.allocator, 2, .{ .dx = 20, .dy = 2 });
    try vel.insert(testing.allocator, 3, .{ .dx = 30, .dy = 3 });
    try vel.insert(testing.allocator, 5, .{ .dx = 50, .dy = 5 });
    try vel.insert(testing.allocator, 7, .{ .dx = 70, .dy = 7 });

    try health.insert(testing.allocator, 1, .{ .hp = 100 });
    try health.insert(testing.allocator, 2, .{ .hp = 80 });
    try health.insert(testing.allocator, 5, .{ .hp = 60 });

    try mana.insert(testing.allocator, 1, .{ .mp = 50 });
    try mana.insert(testing.allocator, 5, .{ .mp = 25 });
    try mana.insert(testing.allocator, 6, .{ .mp = 99 });
    try mana.insert(testing.allocator, 7, .{ .mp = 88 });

    try armor.insert(testing.allocator, 1, .{ .def = 10 });
    try armor.insert(testing.allocator, 5, .{ .def = 20 });
    try armor.insert(testing.allocator, 6, .{ .def = 30 });
    try armor.insert(testing.allocator, 7, .{ .def = 40 });
    try armor.insert(testing.allocator, 8, .{ .def = 50 });

    // 1-store join (Read)
    {
        var count: usize = 0;
        var sum_x: f32 = 0;
        var it = join(.{ .pos = access.Read(Pos).init(&pos) });
        try testing.expectEqual(@as(usize, 0), it.driverIndex());
        while (it.next()) |e| {
            try testing.expectEqual(*const Pos, @TypeOf(e.pos));
            count += 1;
            sum_x += e.pos.x;
        }
        try testing.expectEqual(@as(usize, 6), count);
        try testing.expectEqual(@as(f32, 22), sum_x);
    }

    // 2-store join (Write + Read)
    {
        var count: usize = 0;
        var it = join(.{
            .pos = access.Write(Pos).init(&pos),
            .vel = access.Read(Vel).init(&vel),
        });
        try testing.expectEqual(@as(usize, 1), it.driverIndex()); // vel has 5 < pos 6
        while (it.next()) |e| {
            try testing.expectEqual(*Pos, @TypeOf(e.pos));
            try testing.expectEqual(*const Vel, @TypeOf(e.vel));
            e.pos.x += e.vel.dx;
            count += 1;
        }
        try testing.expectEqual(@as(usize, 5), count);
        try testing.expectEqual(@as(f32, 11), pos.get(1).?.x);
        try testing.expectEqual(@as(f32, 4), pos.get(4).?.x); // untouched
    }

    // 3-store join (ReadField + WriteField + *SparseSet)
    {
        var count: usize = 0;
        var it = join(.{
            .pos = access.ReadField(.pos, Pos).init(&pos),
            .vel = access.WriteField(.vel, Vel).init(&vel),
            .hp = &health,
        });
        try testing.expectEqual(@as(usize, 2), it.driverIndex()); // health has 3
        while (it.next()) |e| {
            try testing.expectEqual(*const Pos, @TypeOf(e.pos));
            try testing.expectEqual(*Vel, @TypeOf(e.vel));
            try testing.expectEqual(*Health, @TypeOf(e.hp));
            e.hp.hp -= 5;
            e.vel.dy += 1;
            count += 1;
        }
        try testing.expectEqual(@as(usize, 3), count);
        try testing.expectEqual(@as(i32, 95), health.get(1).?.hp);
        try testing.expectEqual(@as(i32, 75), health.get(2).?.hp);
        try testing.expectEqual(@as(i32, 55), health.get(5).?.hp);
    }

    // 5-store join mixing all 4 handle kinds (health has 3, drives; e2 misses mana/armor)
    {
        const const_armor: *const SparseSet(Armor) = &armor;
        var ids: [2]EntityIdType = undefined;
        var n: usize = 0;
        var it = join(.{
            .pos = access.Read(Pos).init(&pos),
            .vel = access.Write(Vel).init(&vel),
            .hp = access.ReadField(.health, Health).init(&health),
            .mp = &mana,
            .arm = const_armor,
        });
        // health has 3 < mana (4) < vel/armor (5) < pos (6)
        try testing.expectEqual(@as(usize, 2), it.driverIndex());
        while (it.next()) |e| {
            try testing.expectEqual(*const Pos, @TypeOf(e.pos));
            try testing.expectEqual(*Vel, @TypeOf(e.vel));
            try testing.expectEqual(*const Health, @TypeOf(e.hp));
            try testing.expectEqual(*Mana, @TypeOf(e.mp));
            try testing.expectEqual(*const Armor, @TypeOf(e.arm));
            e.mp.mp += @intCast(e.arm.def);
            ids[n] = e.entity;
            n += 1;
        }
        try testing.expectEqual(@as(usize, 2), n);
        try testing.expectEqual(@as(EntityIdType, 1), ids[0]);
        try testing.expectEqual(@as(EntityIdType, 5), ids[1]);
        try testing.expectEqual(@as(i32, 60), mana.get(1).?.mp);
        try testing.expectEqual(@as(i32, 45), mana.get(5).?.mp);
        try testing.expectEqual(@as(i32, 99), mana.get(6).?.mp); // untouched
        try testing.expectEqual(@as(i32, 88), mana.get(7).?.mp); // untouched
    }
}

test "join - dynamic smallest-driver selection flips with cardinality and empty fast-path" {
    var a: SparseSet(Pos) = .empty;
    defer a.deinit(testing.allocator);
    var b: SparseSet(Vel) = .empty;
    defer b.deinit(testing.allocator);

    // Empty fast-path: both empty
    {
        var it = join(.{ .a = &a, .b = &b });
        try testing.expectEqual(@as(usize, 0), it.driverIndex());
        try testing.expect(it.next() == null);
    }

    // Empty fast-path: only second store is empty
    try a.insert(testing.allocator, 1, .{ .x = 1, .y = 2 });
    try a.insert(testing.allocator, 2, .{ .x = 3, .y = 4 });
    {
        var it = join(.{ .a = &a, .b = &b });
        try testing.expectEqual(@as(usize, 1), it.driverIndex());
        try testing.expectEqual(@as(usize, 0), it.driver_entities.len);
        try testing.expect(it.next() == null);
    }

    // a has 2, b has 1 -> driver should be index 1 (b)
    try b.insert(testing.allocator, 2, .{ .dx = 5, .dy = 6 });
    {
        var it = join(.{ .a = &a, .b = &b });
        try testing.expectEqual(@as(usize, 1), it.driverIndex());
        const first = it.next().?;
        try testing.expectEqual(@as(EntityIdType, 2), first.entity);
        try testing.expect(it.next() == null);
    }

    // Grow b to 3 so a (2) becomes smaller -> driver should flip to index 0 (a)
    try b.insert(testing.allocator, 1, .{ .dx = 1, .dy = 1 });
    try b.insert(testing.allocator, 3, .{ .dx = 9, .dy = 9 });
    {
        var it = join(.{ .a = &a, .b = &b });
        try testing.expectEqual(@as(usize, 0), it.driverIndex());
        var count: usize = 0;
        while (it.next()) |_| count += 1;
        try testing.expectEqual(@as(usize, 2), count);
    }
}

test "joinExclude - 0, 1, and multiple exclusions including ZST tag stores" {
    var pos: SparseSet(Pos) = .empty;
    defer pos.deinit(testing.allocator);
    var vel: SparseSet(Vel) = .empty;
    defer vel.deinit(testing.allocator);
    var frozen: SparseSet(Frozen) = .empty;
    defer frozen.deinit(testing.allocator);
    var dead: SparseSet(Dead) = .empty;
    defer dead.deinit(testing.allocator);
    var health: SparseSet(Health) = .empty;
    defer health.deinit(testing.allocator);

    for (1..6) |i| {
        const eid: EntityIdType = @intCast(i);
        try pos.insert(testing.allocator, eid, .{ .x = @floatFromInt(i), .y = 0 });
        try vel.insert(testing.allocator, eid, .{ .dx = 1, .dy = 0 });
    }
    try frozen.insert(testing.allocator, 2, .{});
    try dead.insert(testing.allocator, 4, .{});
    try health.insert(testing.allocator, 5, .{ .hp = 0 });

    // 0 exclusions (.{}) matches all 5
    {
        var count: usize = 0;
        var it = joinExclude(.{ .pos = &pos, .vel = &vel }, .{});
        while (it.next()) |_| count += 1;
        try testing.expectEqual(@as(usize, 5), count);
    }

    // 1 exclusion (Read(Frozen)) skips e2
    {
        var sum: EntityIdType = 0;
        var count: usize = 0;
        var it = joinExclude(
            .{ .pos = access.Read(Pos).init(&pos), .vel = access.Read(Vel).init(&vel) },
            .{access.Read(Frozen).init(&frozen)},
        );
        while (it.next()) |e| {
            try testing.expect(e.entity != 2);
            sum += e.entity;
            count += 1;
        }
        try testing.expectEqual(@as(usize, 4), count);
        try testing.expectEqual(@as(EntityIdType, 1 + 3 + 4 + 5), sum);
    }

    // Multiple exclusions mixing Read(ZST), *const SparseSet(ZST), Write(Health)
    {
        const const_dead: *const SparseSet(Dead) = &dead;
        var visited: [2]EntityIdType = undefined;
        var n: usize = 0;
        var it = joinExclude(
            .{ .pos = &pos, .vel = &vel },
            .{ access.Read(Frozen).init(&frozen), const_dead, access.Write(Health).init(&health) },
        );
        while (it.next()) |e| {
            visited[n] = e.entity;
            n += 1;
        }
        try testing.expectEqual(@as(usize, 2), n);
        try testing.expectEqual(@as(EntityIdType, 1), visited[0]);
        try testing.expectEqual(@as(EntityIdType, 3), visited[1]);
    }
}

test "join - ZST components in includes as both driver and non-driver, and in excludes" {
    var pos: SparseSet(Pos) = .empty;
    defer pos.deinit(testing.allocator);
    var poisoned: SparseSet(Poisoned) = .empty;
    defer poisoned.deinit(testing.allocator);
    var frozen: SparseSet(Frozen) = .empty;
    defer frozen.deinit(testing.allocator);

    try pos.insert(testing.allocator, 10, .{ .x = 1, .y = 0 });
    try pos.insert(testing.allocator, 20, .{ .x = 2, .y = 0 });
    try pos.insert(testing.allocator, 30, .{ .x = 3, .y = 0 });

    // ZST as driver (poisoned has 2 < pos 3)
    try poisoned.insert(testing.allocator, 10, .{});
    try poisoned.insert(testing.allocator, 30, .{});
    try frozen.insert(testing.allocator, 30, .{});

    {
        var it = joinExclude(
            .{
                .pos = access.Write(Pos).init(&pos),
                .poison = access.Read(Poisoned).init(&poisoned),
            },
            .{access.Read(Frozen).init(&frozen)},
        );
        try testing.expectEqual(@as(usize, 1), it.driverIndex()); // ZST store is driver
        const first = it.next().?;
        try testing.expectEqual(@as(EntityIdType, 10), first.entity);
        try testing.expectEqual(*Pos, @TypeOf(first.pos));
        try testing.expectEqual(*const Poisoned, @TypeOf(first.poison));
        first.pos.x = 99;
        try testing.expect(it.next() == null);
        try testing.expectEqual(@as(f32, 99), pos.get(10).?.x);
    }

    // ZST as non-driver (poisoned grows to 4 > pos 3), mutable *Poisoned and raw *SparseSet(Poisoned)
    try poisoned.insert(testing.allocator, 20, .{});
    try poisoned.insert(testing.allocator, 40, .{});
    {
        var count: usize = 0;
        var it = join(.{
            .pos = access.Read(Pos).init(&pos),
            .poison = access.Write(Poisoned).init(&poisoned),
        });
        try testing.expectEqual(@as(usize, 0), it.driverIndex()); // pos (3) is driver, ZST (4) is non-driver
        while (it.next()) |e| {
            try testing.expectEqual(*const Pos, @TypeOf(e.pos));
            try testing.expectEqual(*Poisoned, @TypeOf(e.poison));
            count += 1;
        }
        try testing.expectEqual(@as(usize, 3), count);
    }

    // Raw *SparseSet(ZST) as driver (frozen has 1 < pos 3)
    {
        var it = join(.{
            .pos = &pos,
            .frozen = &frozen,
        });
        try testing.expectEqual(@as(usize, 1), it.driverIndex());
        const e = it.next().?;
        try testing.expectEqual(@as(EntityIdType, 30), e.entity);
        try testing.expectEqual(*Pos, @TypeOf(e.pos));
        try testing.expectEqual(*Frozen, @TypeOf(e.frozen));
        try testing.expect(it.next() == null);
    }
}

test "join - duplicate component types via ReadField and WriteField" {
    var pos: SparseSet(Vec2) = .empty;
    defer pos.deinit(testing.allocator);
    var prev_pos: SparseSet(Vec2) = .empty;
    defer prev_pos.deinit(testing.allocator);

    try pos.insert(testing.allocator, 1, .{ .x = 10, .y = 20 });
    try pos.insert(testing.allocator, 2, .{ .x = 30, .y = 40 });
    try prev_pos.insert(testing.allocator, 1, .{ .x = 0, .y = 0 });
    try prev_pos.insert(testing.allocator, 2, .{ .x = 5, .y = 5 });
    try prev_pos.insert(testing.allocator, 3, .{ .x = 9, .y = 9 });

    var it = join(.{
        .pos = access.ReadField(.pos, Vec2).init(&pos),
        .prev = access.WriteField(.prev_pos, Vec2).init(&prev_pos),
    });
    try testing.expectEqual(@as(usize, 0), it.driverIndex());
    while (it.next()) |e| {
        try testing.expectEqual(*const Vec2, @TypeOf(e.pos));
        try testing.expectEqual(*Vec2, @TypeOf(e.prev));
        e.prev.* = e.pos.*;
    }

    try testing.expectEqual(@as(f32, 10), prev_pos.get(1).?.x);
    try testing.expectEqual(@as(f32, 20), prev_pos.get(1).?.y);
    try testing.expectEqual(@as(f32, 30), prev_pos.get(2).?.x);
    try testing.expectEqual(@as(f32, 40), prev_pos.get(2).?.y);
    try testing.expectEqual(@as(f32, 9), prev_pos.get(3).?.x); // untouched
}

test "join - mutation through Write/*SparseSet and const pointer enforcement on Read/*const SparseSet" {
    var pos: SparseSet(Pos) = .empty;
    defer pos.deinit(testing.allocator);
    var vel: SparseSet(Vel) = .empty;
    defer vel.deinit(testing.allocator);
    var hp: SparseSet(Health) = .empty;
    defer hp.deinit(testing.allocator);
    var mp: SparseSet(Mana) = .empty;
    defer mp.deinit(testing.allocator);

    try pos.insert(testing.allocator, 7, .{ .x = 1, .y = 2 });
    try vel.insert(testing.allocator, 7, .{ .dx = 3, .dy = 4 });
    try hp.insert(testing.allocator, 7, .{ .hp = 50 });
    try mp.insert(testing.allocator, 7, .{ .mp = 10 });

    const const_vel: *const SparseSet(Vel) = &vel;

    var it = join(.{
        .pos = access.Write(Pos).init(&pos),
        .vel = const_vel,
        .hp = &hp,
        .mp = access.Read(Mana).init(&mp),
    });
    const e = it.next().?;
    try testing.expectEqual(*Pos, @TypeOf(e.pos));
    try testing.expectEqual(*const Vel, @TypeOf(e.vel));
    try testing.expectEqual(*Health, @TypeOf(e.hp));
    try testing.expectEqual(*const Mana, @TypeOf(e.mp));

    try testing.expect(!@typeInfo(@TypeOf(e.pos)).pointer.attrs.@"const");
    try testing.expect(@typeInfo(@TypeOf(e.vel)).pointer.attrs.@"const");
    try testing.expect(!@typeInfo(@TypeOf(e.hp)).pointer.attrs.@"const");
    try testing.expect(@typeInfo(@TypeOf(e.mp)).pointer.attrs.@"const");

    e.pos.x += e.vel.dx;
    e.pos.y += e.vel.dy;
    e.hp.hp += e.mp.mp;

    try testing.expect(it.next() == null);
    try testing.expectEqual(@as(f32, 4), pos.get(7).?.x);
    try testing.expectEqual(@as(f32, 6), pos.get(7).?.y);
    try testing.expectEqual(@as(i32, 60), hp.get(7).?.hp);
}

test "join - integration inside SimSchedule and read-only RenderSchedule" {
    const TestStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        frozen: SparseSet(Frozen),
        prev_pos: SparseSet(Pos),
    };
    const TestWorld = world_mod.World(.{ .stores = TestStores });
    const SimCtx = struct { dt: f32 };
    const RenderCtx = struct {
        drawn_count: *usize,
        sum_x: *f32,
    };

    const IntegrateSystem = struct {
        pub fn run(
            ctx: SimCtx,
            pos: access.WriteField(.pos, Pos),
            prev: access.WriteField(.prev_pos, Pos),
            vel: access.Read(Vel),
            frozen: access.Read(Frozen),
        ) void {
            var it = joinExclude(
                .{ .pos = pos, .prev = prev, .vel = vel },
                .{frozen},
            );
            while (it.next()) |e| {
                e.prev.* = e.pos.*;
                e.pos.x += e.vel.dx * ctx.dt;
                e.pos.y += e.vel.dy * ctx.dt;
            }
        }
    };

    const RenderSystem = struct {
        pub fn run(
            ctx: RenderCtx,
            pos: access.ReadField(.pos, Pos),
            prev: access.ReadField(.prev_pos, Pos),
        ) void {
            var it = join(.{ .pos = pos, .prev = prev });
            while (it.next()) |e| {
                ctx.drawn_count.* += 1;
                ctx.sum_x.* += (e.pos.x + e.prev.x) * 0.5;
            }
        }
    };

    const SimSchedule = schedule_mod.Schedule(TestWorld, SimCtx, .{
        schedule_mod.stage(.sim, .{IntegrateSystem}),
    });
    const RenderSchedule = schedule_mod.Schedule(TestWorld, RenderCtx, .{
        schedule_mod.stage(.render, .{RenderSystem}),
    });

    try testing.expect(!SimSchedule.is_read_only);
    try testing.expect(RenderSchedule.is_read_only);

    var world = TestWorld.init(testing.allocator);
    defer world.deinit();

    const e1 = try world.createEntity();
    try world.addComponent(e1, .pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e1, .prev_pos, .{ .x = 0, .y = 0 });
    try world.addComponent(e1, .vel, .{ .dx = 10, .dy = 0 });

    const e2 = try world.createEntity();
    try world.addComponent(e2, .pos, .{ .x = 100, .y = 0 });
    try world.addComponent(e2, .prev_pos, .{ .x = 100, .y = 0 });
    try world.addComponent(e2, .vel, .{ .dx = 50, .dy = 0 });
    try world.addComponent(e2, .frozen, .{});

    var sim = try SimSchedule.init(testing.allocator);
    defer sim.deinit();
    var render = try RenderSchedule.init(testing.allocator);
    defer render.deinit();

    try sim.runSingleThreaded(&world, .{ .dt = 1.0 });

    // e1 moved from 0 -> 10 (prev 0); e2 frozen at 100 (prev 100)
    try testing.expectEqual(@as(f32, 10), world.stores.pos.get(e1.id).?.x);
    try testing.expectEqual(@as(f32, 0), world.stores.prev_pos.get(e1.id).?.x);
    try testing.expectEqual(@as(f32, 100), world.stores.pos.get(e2.id).?.x);

    const const_world: *const TestWorld = &world;
    var drawn: usize = 0;
    var sum_x: f32 = 0;
    try render.runSingleThreaded(const_world, .{ .drawn_count = &drawn, .sum_x = &sum_x });

    try testing.expectEqual(@as(usize, 2), drawn);
    // e1 midpoint = (10 + 0) * 0.5 = 5; e2 midpoint = (100 + 100) * 0.5 = 100
    try testing.expectEqual(@as(f32, 105), sum_x);
}
