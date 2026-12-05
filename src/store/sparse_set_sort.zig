const std = @import("std");
const SparseSet = @import("./sparse_set.zig").SparseSet;
const EntityIdType = @import("../entity/constants.zig").EntityIdType;

/// Reorders a single SparseSet so that the entities in `entities` occupy
/// dense slots [0..entities.len] in the given order.
///
/// Entities in `store` but absent from `entities` fill the suffix in
/// unspecified order.
///
/// Panics if any entity in `entities` is not present in `store` — the caller
/// must ensure `entities` is a subset of the store's entities. Typically
/// `entities` is the `entities()` slice of another (primary) store that is a
/// subset of this one.
///
/// Typical use — sort pos by vel's ordering when vel ⊆ pos:
///   SparseSetGroupSorter(Pos).sort(&pos, vel.entities());
///   // pos.entities()[0..vel.count()] == vel.entities()
///
/// Algorithm: for each entity in `entities` at target index i, look up its
/// current dense index j and swap it into slot i. O(N) where N = entities.len.
pub fn SparseSetGroupSorter(comptime T: type) type {
    const SparseSetType = SparseSet(T);

    return struct {
        /// Reorder `store` so that `entities[0..n]` occupies dense slots [0..n]
        /// in that exact order. Non-listed entities fill the suffix in unspecified order.
        /// `entities` must only contain entity IDs that are present in `store`.
        pub fn sort(store: *SparseSetType, entities: []const EntityIdType) void {
            for (entities, 0..) |entity, i| {
                const j = store.indexOf(entity).?;
                store.swapDense(i, j);
            }
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

test "sort - sort pos by vel entities, prefix aligns (core use-case)" {
    var pos: SparseSet(f32) = .empty;
    defer pos.deinit(testing.allocator);
    var vel: SparseSet(f32) = .empty;
    defer vel.deinit(testing.allocator);

    try pos.insert(testing.allocator, 1, 1.0);
    try pos.insert(testing.allocator, 2, 2.0);
    try pos.insert(testing.allocator, 3, 3.0);
    try vel.insert(testing.allocator, 3, 30.0);
    try vel.insert(testing.allocator, 2, 20.0);

    SparseSetGroupSorter(f32).sort(&pos, vel.entities());

    try testing.expectEqual(vel.entities()[0], pos.entities()[0]);
    try testing.expectEqual(vel.entities()[1], pos.entities()[1]);
    try testing.expectEqual(@as(f32, 2.0), pos.get(2).?.*);
    try testing.expectEqual(@as(f32, 3.0), pos.get(3).?.*);
    try testing.expectEqual(@as(f32, 1.0), pos.get(1).?.*);
}

test "sort - three stores aligned by sorting larger stores by smallest" {
    var pos: SparseSet(f32) = .empty;
    defer pos.deinit(testing.allocator);
    var vel: SparseSet(f32) = .empty;
    defer vel.deinit(testing.allocator);
    var hp: SparseSet(i32) = .empty;
    defer hp.deinit(testing.allocator);

    try pos.insert(testing.allocator, 1, 1.0);
    try pos.insert(testing.allocator, 2, 2.0);
    try pos.insert(testing.allocator, 3, 3.0);
    try vel.insert(testing.allocator, 3, 30.0);
    try vel.insert(testing.allocator, 2, 20.0);
    try hp.insert(testing.allocator, 3, 200);
    try hp.insert(testing.allocator, 2, 100);

    SparseSetGroupSorter(f32).sort(&pos, vel.entities());
    SparseSetGroupSorter(i32).sort(&hp, vel.entities());

    try testing.expectEqual(vel.entities()[0], pos.entities()[0]);
    try testing.expectEqual(vel.entities()[1], pos.entities()[1]);
    try testing.expectEqual(vel.entities()[0], hp.entities()[0]);
    try testing.expectEqual(vel.entities()[1], hp.entities()[1]);
}

test "sort - prefix order and sparse pages consistent" {
    var store: SparseSet(i32) = .empty;
    defer store.deinit(testing.allocator);
    try store.insert(testing.allocator, 1, 10);
    try store.insert(testing.allocator, 2, 20);
    try store.insert(testing.allocator, 3, 30);
    try store.insert(testing.allocator, 4, 40);

    SparseSetGroupSorter(i32).sort(&store, &.{ 3, 1 });

    try testing.expectEqual(@as(EntityIdType, 3), store.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 1), store.entities()[1]);
    try testing.expectEqual(@as(i32, 10), store.get(1).?.*);
    try testing.expectEqual(@as(i32, 20), store.get(2).?.*);
    try testing.expectEqual(@as(i32, 30), store.get(3).?.*);
    try testing.expectEqual(@as(i32, 40), store.get(4).?.*);
}

test "sort - suffix contains all non-group entities" {
    var store: SparseSet(i32) = .empty;
    defer store.deinit(testing.allocator);
    try store.insert(testing.allocator, 1, 1);
    try store.insert(testing.allocator, 2, 2);
    try store.insert(testing.allocator, 3, 3);
    try store.insert(testing.allocator, 4, 4);
    try store.insert(testing.allocator, 5, 5);

    SparseSetGroupSorter(i32).sort(&store, &.{ 4, 2 });

    try testing.expectEqual(@as(EntityIdType, 4), store.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 2), store.entities()[1]);
    var found: u8 = 0;
    for (store.entities()[2..]) |eid| {
        if (eid == 1 or eid == 3 or eid == 5) found += 1;
    }
    try testing.expectEqual(@as(u8, 3), found);
}

test "sort - empty entity list is no-op" {
    var store: SparseSet(i32) = .empty;
    defer store.deinit(testing.allocator);
    try store.insert(testing.allocator, 1, 10);
    try store.insert(testing.allocator, 2, 20);

    const before_0 = store.entities()[0];
    const before_1 = store.entities()[1];

    SparseSetGroupSorter(i32).sort(&store, &.{});

    try testing.expectEqual(before_0, store.entities()[0]);
    try testing.expectEqual(before_1, store.entities()[1]);
}

test "sort - full store reordered" {
    var store: SparseSet(i32) = .empty;
    defer store.deinit(testing.allocator);
    try store.insert(testing.allocator, 1, 10);
    try store.insert(testing.allocator, 2, 20);
    try store.insert(testing.allocator, 3, 30);

    SparseSetGroupSorter(i32).sort(&store, &.{ 3, 2, 1 });

    try testing.expectEqual(@as(EntityIdType, 3), store.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 2), store.entities()[1]);
    try testing.expectEqual(@as(EntityIdType, 1), store.entities()[2]);
    try testing.expectEqual(@as(i32, 30), store.get(3).?.*);
    try testing.expectEqual(@as(i32, 20), store.get(2).?.*);
    try testing.expectEqual(@as(i32, 10), store.get(1).?.*);
}

test "sort - idempotent on already-sorted store" {
    var store: SparseSet(i32) = .empty;
    defer store.deinit(testing.allocator);
    try store.insert(testing.allocator, 1, 10);
    try store.insert(testing.allocator, 2, 20);
    try store.insert(testing.allocator, 3, 30);

    SparseSetGroupSorter(i32).sort(&store, &.{ 1, 2 });
    SparseSetGroupSorter(i32).sort(&store, &.{ 1, 2 });

    try testing.expectEqual(@as(EntityIdType, 1), store.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 2), store.entities()[1]);
    try testing.expectEqual(@as(i32, 10), store.get(1).?.*);
    try testing.expectEqual(@as(i32, 20), store.get(2).?.*);
}
