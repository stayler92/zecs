const std = @import("std");
const builtin = @import("builtin");
const constants = @import("constants.zig");
const EntityIdType = constants.EntityIdType;
const GenerationType = constants.GenerationType;
const EntityRef = constants.EntityRef;
const log = @import("../log.zig");

/// Lock-free atomic entity ID reserver for deferred `Commands.spawn()`.
///
/// Snapshot-and-commit model:
/// 1. Before a reservation window (`World.beginReservations()` / `World.reserver()`),
///    `begin` snapshots the current `recycled` and `generations` slices (both
///    immutable while the window is open) plus `next_entity`.
/// 2. Any number of threads may call `reserve()` concurrently without locks:
///    - First CAS-pops an index from `recycled_cursor` and pairs it with the
///      next even generation (`generations[id] +% 1`) without mutating `generations`.
///    - Once `recycled_cursor` reaches 0, CAS-increments `next_entity` (guarding
///      against `maxInt(EntityIdType)` overflow) and returns even generation 0.
/// 3. At the sync point (`World.commitReservations()`), `commit` extends
///    `generations` with 0s for freshly allocated IDs (fallible step first),
///    then transitions popped recycled slots from odd to even (`+%= 1`), shrinks
///    `recycled.items.len` to `recycled_cursor`, updates `next_entity`, and clears
///    internal slices so `World` retains zero self-referential pointers.
pub const EntityReserver = struct {
    recycled: []const EntityIdType = &.{},
    generations: []const GenerationType = &.{},
    recycled_cursor: std.atomic.Value(usize) = .init(0),
    next_entity: std.atomic.Value(EntityIdType) = .init(0),
    active: if (builtin.mode.runtimeSafety()) bool else void = if (builtin.mode.runtimeSafety()) false else {},

    pub const empty: EntityReserver = .{};

    /// Open a reservation window over immutable snapshots of `recycled`,
    /// `generations`, and `next_entity`.
    pub fn begin(
        self: *EntityReserver,
        recycled: []const EntityIdType,
        generations: []const GenerationType,
        next_entity: EntityIdType,
    ) void {
        self.recycled = recycled;
        self.generations = generations;
        self.recycled_cursor.store(recycled.len, .release);
        self.next_entity.store(next_entity, .release);
        if (comptime builtin.mode.runtimeSafety()) self.active = true;
        log.trace(.entity, "EntityReserver.begin: recycled={d}, next_entity={d}", .{
            recycled.len,
            next_entity,
        });
    }

    /// Lock-free atomic reservation of one `EntityRef`. Safe to call concurrently
    /// from multiple worker threads during an active reservation window.
    ///
    /// Guarantees uniqueness across concurrent callers, but numeric IDs assigned
    /// across parallel threads reflect thread arrival order rather than system
    /// declaration order.
    pub fn reserve(self: *EntityReserver) error{TooManyEntities}!EntityRef {
        if (comptime builtin.mode.runtimeSafety()) {
            std.debug.assert(self.active);
        }
        var cur = self.recycled_cursor.load(.acquire);
        while (cur > 0) {
            if (self.recycled_cursor.cmpxchgWeak(cur, cur - 1, .acq_rel, .acquire)) |updated| {
                cur = updated;
            } else {
                const id = self.recycled[cur - 1];
                const g = self.generations[id];
                std.debug.assert((g & 1) == 1);
                const next_gen = g +% 1;
                log.trace(.entity, "EntityReserver.reserve: recycled id={d} gen={d}", .{ id, next_gen });
                return .{ .id = id, .gen = next_gen };
            }
        }

        var next = self.next_entity.load(.acquire);
        while (true) {
            if (next >= std.math.maxInt(EntityIdType)) {
                log.warn(.entity, "EntityReserver.reserve: entity limit reached ({d})", .{next});
                return error.TooManyEntities;
            }
            if (self.next_entity.cmpxchgWeak(next, next + 1, .acq_rel, .acquire)) |updated| {
                next = updated;
            } else {
                log.trace(.entity, "EntityReserver.reserve: fresh id={d} gen=0", .{next});
                return .{ .id = next, .gen = 0 };
            }
        }
    }

    /// Commit all reserved IDs back to `World`'s entity registry (single-threaded).
    /// OOM-safe: allocates `generations` growth before mutating `recycled` or `next_entity`.
    pub fn commit(
        self: *EntityReserver,
        allocator: std.mem.Allocator,
        recycled: *std.ArrayList(EntityIdType),
        generations: *std.ArrayList(GenerationType),
        next_entity: *EntityIdType,
    ) std.mem.Allocator.Error!void {
        const new_recycled_len = self.recycled_cursor.load(.acquire);
        const new_next = self.next_entity.load(.acquire);
        const old_next = next_entity.*;
        const reused = recycled.items.len - new_recycled_len;
        std.debug.assert(new_recycled_len <= recycled.items.len);
        std.debug.assert(new_next >= old_next);

        const extra: usize = @intCast(new_next - old_next);
        if (extra > 0) {
            try generations.appendNTimes(allocator, 0, extra);
        }

        // Infallible commit: transition popped recycled slots from odd (dead) to even (alive).
        for (recycled.items[new_recycled_len..]) |id| {
            std.debug.assert((generations.items[id] & 1) == 1);
            generations.items[id] +%= 1;
        }

        recycled.items.len = new_recycled_len;
        next_entity.* = new_next;
        self.recycled = &.{};
        self.generations = &.{};
        if (comptime builtin.mode.runtimeSafety()) self.active = false;
        log.trace(.entity, "EntityReserver.commit: reused={d}, fresh={d}, next_entity={d}", .{
            reused,
            extra,
            new_next,
        });
    }
};

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

test "EntityReserver - reuses recycled IDs first then increments next_entity" {
    var recycled: std.ArrayList(EntityIdType) = .empty;
    defer recycled.deinit(testing.allocator);
    var generations: std.ArrayList(GenerationType) = .empty;
    defer generations.deinit(testing.allocator);

    // Simulate 3 existing entities (0, 1, 2) where 0 (odd gen 3) and 2 (odd gen 1) were destroyed.
    try generations.appendSlice(testing.allocator, &.{ 3, 0, 1 });
    try recycled.appendSlice(testing.allocator, &.{ 0, 2 });
    var next_entity: EntityIdType = 3;

    var reserver: EntityReserver = .empty;
    reserver.begin(recycled.items, generations.items, next_entity);

    const r0 = try reserver.reserve();
    const r1 = try reserver.reserve();
    const r2 = try reserver.reserve();
    const r3 = try reserver.reserve();

    // LIFO reuse of recycled slots with their next even generations
    try testing.expectEqual(EntityRef{ .id = 2, .gen = 2 }, r0);
    try testing.expectEqual(EntityRef{ .id = 0, .gen = 4 }, r1);
    // Fresh IDs starting from next_entity with even gen 0
    try testing.expectEqual(EntityRef{ .id = 3, .gen = 0 }, r2);
    try testing.expectEqual(EntityRef{ .id = 4, .gen = 0 }, r3);

    // Before commit, BOTH recycled and fresh reservations report not alive
    try testing.expect(!constants.isAlive(&generations, r0));
    try testing.expect(!constants.isAlive(&generations, r1));
    try testing.expect(!constants.isAlive(&generations, r2));
    try testing.expect(!constants.isAlive(&generations, r3));

    try reserver.commit(testing.allocator, &recycled, &generations, &next_entity);

    try testing.expectEqual(@as(usize, 0), recycled.items.len);
    try testing.expectEqual(@as(EntityIdType, 5), next_entity);
    try testing.expectEqual(@as(usize, 5), generations.items.len);
    try testing.expect(constants.isAlive(&generations, r0));
    try testing.expect(constants.isAlive(&generations, r1));
    try testing.expect(constants.isAlive(&generations, r2));
    try testing.expect(constants.isAlive(&generations, r3));
}

test "EntityReserver - OOM during commit leaves generations and recycled intact" {
    var recycled: std.ArrayList(EntityIdType) = .empty;
    defer recycled.deinit(testing.allocator);
    var generations: std.ArrayList(GenerationType) = .empty;
    defer generations.deinit(testing.allocator);

    // Exact capacity of 2 so appending fresh IDs forces reallocation
    try generations.ensureTotalCapacityPrecise(testing.allocator, 2);
    generations.appendSliceAssumeCapacity(&.{ 1, 0 });
    try recycled.append(testing.allocator, 0);
    var next_entity: EntityIdType = 2;

    var reserver: EntityReserver = .empty;
    reserver.begin(recycled.items, generations.items, next_entity);

    const r_recycled = try reserver.reserve();
    const r_fresh = try reserver.reserve();
    try testing.expectEqual(EntityRef{ .id = 0, .gen = 2 }, r_recycled);
    try testing.expectEqual(EntityRef{ .id = 2, .gen = 0 }, r_fresh);

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        reserver.commit(failing.allocator(), &recycled, &generations, &next_entity),
    );

    // State must be completely unchanged after OOM
    try testing.expectEqualSlices(GenerationType, &.{ 1, 0 }, generations.items);
    try testing.expectEqualSlices(EntityIdType, &.{0}, recycled.items);
    try testing.expectEqual(@as(EntityIdType, 2), next_entity);
    try testing.expect(!constants.isAlive(&generations, r_recycled));
    try testing.expect(!constants.isAlive(&generations, r_fresh));

    // Retrying with a working allocator commits cleanly
    try reserver.commit(testing.allocator, &recycled, &generations, &next_entity);
    try testing.expect(constants.isAlive(&generations, r_recycled));
    try testing.expect(constants.isAlive(&generations, r_fresh));
}

test "EntityReserver - detects TooManyEntities at maxInt sentinel" {
    var recycled: std.ArrayList(EntityIdType) = .empty;
    defer recycled.deinit(testing.allocator);
    var generations: std.ArrayList(GenerationType) = .empty;
    defer generations.deinit(testing.allocator);

    var reserver: EntityReserver = .empty;
    reserver.begin(recycled.items, generations.items, std.math.maxInt(EntityIdType) - 1);

    const last_valid = try reserver.reserve();
    try testing.expectEqual(std.math.maxInt(EntityIdType) - 1, last_valid.id);
    try testing.expectError(error.TooManyEntities, reserver.reserve());
}

test "EntityReserver - concurrent multi-threaded reservations are unique and reuse recycled slots" {
    const num_threads = 4;
    const per_thread = 128;
    const total = num_threads * per_thread;

    var recycled: std.ArrayList(EntityIdType) = .empty;
    defer recycled.deinit(testing.allocator);
    var generations: std.ArrayList(GenerationType) = .empty;
    defer generations.deinit(testing.allocator);

    // Seed 64 existing entities; recycle the 32 even ones with odd dead gen = 3.
    var i: EntityIdType = 0;
    while (i < 64) : (i += 1) {
        if (i % 2 == 0) {
            try generations.append(testing.allocator, 3);
            try recycled.append(testing.allocator, i);
        } else {
            try generations.append(testing.allocator, 0);
        }
    }
    var next_entity: EntityIdType = 64;

    var reserver: EntityReserver = .empty;
    reserver.begin(recycled.items, generations.items, next_entity);

    var results: [num_threads][per_thread]EntityRef = undefined;
    var threads: [num_threads]std.Thread = undefined;

    const Worker = struct {
        fn run(r: *EntityReserver, out: *[per_thread]EntityRef) void {
            for (out) |*slot| {
                slot.* = r.reserve() catch unreachable;
            }
        }
    };

    for (0..num_threads) |t| {
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{ &reserver, &results[t] });
    }
    for (threads) |th| th.join();

    try reserver.commit(testing.allocator, &recycled, &generations, &next_entity);

    try testing.expectEqual(@as(usize, 0), recycled.items.len);
    // 32 recycled + (total - 32) fresh => next_entity = 64 + total - 32
    try testing.expectEqual(@as(EntityIdType, 64 + total - 32), next_entity);

    var seen = std.AutoHashMap(EntityIdType, void).init(testing.allocator);
    defer seen.deinit();
    var reused_count: usize = 0;
    for (results) |batch| {
        for (batch) |ref| {
            const gop = try seen.getOrPut(ref.id);
            try testing.expect(!gop.found_existing);
            try testing.expect(constants.isAlive(&generations, ref));
            if (ref.id < 64) {
                try testing.expectEqual(@as(GenerationType, 4), ref.gen);
                reused_count += 1;
            } else {
                try testing.expectEqual(@as(GenerationType, 0), ref.gen);
            }
        }
    }
    try testing.expectEqual(@as(usize, 32), reused_count);
    try testing.expectEqual(@as(usize, total), seen.count());
}
