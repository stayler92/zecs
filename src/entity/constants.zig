const std = @import("std");

/// Entity ID type — change to u64 if you need more than 4 billion entities
pub const EntityIdType = u32;

/// Generation counter type. Encodes entity liveness in bit 0:
/// - Even generations (`0, 2, 4, ...`) denote live entities.
/// - Odd generations (`1, 3, 5, ...`) denote destroyed or recycled slots.
///
/// Bumped from even to odd on `destroyEntity` and from odd to even when a
/// recycled ID is reallocated, ensuring stale or forged odd handles never
/// match a live entity.
pub const GenerationType = u32;

/// Stable reference to an entity that survives id recycling. Pair the raw
/// id with the generation observed at capture time; the World's generations
/// table is the source of truth and any ref whose `gen` mismatches the
/// current value is stale.
pub const EntityRef = struct {
    id: EntityIdType,
    gen: GenerationType,

    pub const invalid: EntityRef = .{
        .id = std.math.maxInt(EntityIdType),
        .gen = std.math.maxInt(GenerationType),
    };

    pub fn eql(a: EntityRef, b: EntityRef) bool {
        return a.id == b.id and a.gen == b.gen;
    }
};

/// Returns true if `ref` refers to a currently live entity in `generations`.
/// Live entities always carry an even generation (`(gen & 1) == 0`); destroyed
/// or recycled slots carry odd generations.
pub fn isAliveSlice(generations: []const GenerationType, ref: EntityRef) bool {
    if (ref.id >= generations.len) return false;
    return (ref.gen & 1) == 0 and generations[ref.id] == ref.gen;
}

/// Resolve a raw `EntityIdType` to its live generational `EntityRef`, or `null`
/// if `id` is out of bounds or currently dead/recycled (odd generation).
pub fn refOfSlice(generations: []const GenerationType, id: EntityIdType) ?EntityRef {
    if (id >= generations.len) return null;
    const gen = generations[id];
    if ((gen & 1) != 0) return null;
    return .{ .id = id, .gen = gen };
}

pub fn isAlive(generations: *const std.ArrayList(GenerationType), ref: EntityRef) bool {
    return isAliveSlice(generations.items, ref);
}

/// Stale-checked component lookup against any concrete entity store pointer
/// (`*SparseSet(T)` returns `?*T`; `*const SparseSet(T)` returns `?*const T`).
pub fn getComponent(
    generations: *const std.ArrayList(GenerationType),
    ref: EntityRef,
    store: anytype,
) StoreLookupReturn(@TypeOf(store)) {
    if (!isAlive(generations, ref)) return null;
    const ptr_info = @typeInfo(@TypeOf(store)).pointer;
    if (comptime ptr_info.attrs.@"const") {
        return store.get(ref.id);
    } else {
        return store.getMut(ref.id);
    }
}

fn StoreLookupReturn(comptime StorePtr: type) type {
    const info = @typeInfo(StorePtr);
    if (info != .pointer) @compileError("getComponent expects a pointer to an entity store, got " ++ @typeName(StorePtr));
    const Elem = info.pointer.child.Elem;
    return if (info.pointer.attrs.@"const") ?*const Elem else ?*Elem;
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;

test "getComponent - supports both mutable and const SparseSet pointers" {
    var gens: std.ArrayList(GenerationType) = .empty;
    defer gens.deinit(testing.allocator);
    try gens.append(testing.allocator, 0);

    var store: SparseSet(i32) = .empty;
    defer store.deinit(testing.allocator);
    try store.insert(testing.allocator, 0, 42);

    const ref: EntityRef = .{ .id = 0, .gen = 0 };

    const mut_ptr = getComponent(&gens, ref, &store).?;
    mut_ptr.* = 99;

    const const_store: *const SparseSet(i32) = &store;
    const const_ptr = getComponent(&gens, ref, const_store).?;
    try testing.expectEqual(@as(i32, 99), const_ptr.*);

    // Stale generation returns null
    const stale: EntityRef = .{ .id = 0, .gen = 1 };
    try testing.expect(getComponent(&gens, stale, &store) == null);
    try testing.expect(getComponent(&gens, stale, const_store) == null);
}

test "isAliveSlice & refOfSlice - even/odd generation liveness and bounds checks" {
    // id 0: live (gen 0), id 1: dead/recycled (gen 1), id 2: live recycled (gen 2), id 3: dead (gen 3)
    const gens = [_]GenerationType{ 0, 1, 2, 3 };

    // Live even generations
    try testing.expect(isAliveSlice(&gens, .{ .id = 0, .gen = 0 }));
    try testing.expect(isAliveSlice(&gens, .{ .id = 2, .gen = 2 }));
    try testing.expectEqual(EntityRef{ .id = 0, .gen = 0 }, refOfSlice(&gens, 0).?);
    try testing.expectEqual(EntityRef{ .id = 2, .gen = 2 }, refOfSlice(&gens, 2).?);

    // Stale even generation on a live slot
    try testing.expect(!isAliveSlice(&gens, .{ .id = 2, .gen = 0 }));

    // Dead/recycled odd slots: forged matching odd generation MUST still report false
    try testing.expect(!isAliveSlice(&gens, .{ .id = 1, .gen = 0 }));
    try testing.expect(!isAliveSlice(&gens, .{ .id = 1, .gen = 1 }));
    try testing.expect(!isAliveSlice(&gens, .{ .id = 3, .gen = 3 }));
    try testing.expect(refOfSlice(&gens, 1) == null);
    try testing.expect(refOfSlice(&gens, 3) == null);

    // Invalid sentinel and out-of-bounds IDs
    try testing.expect(!isAliveSlice(&gens, EntityRef.invalid));
    try testing.expect(!isAliveSlice(&gens, .{ .id = 4, .gen = 0 }));
    try testing.expect(!isAliveSlice(&gens, .{ .id = 999, .gen = 0 }));
    try testing.expect(refOfSlice(&gens, 4) == null);
    try testing.expect(refOfSlice(&gens, EntityRef.invalid.id) == null);
}
