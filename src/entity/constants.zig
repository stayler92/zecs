const std = @import("std");

/// Entity ID type — change to u64 if you need more than 4 billion entities
pub const EntityIdType = u32;

/// Generation counter type. Bumped each time an entity id is destroyed so
/// that references captured before destruction (across ticks, in command
/// payloads, in selection state) can be detected as stale before
/// being applied to a recycled id.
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

pub fn isAlive(generations: *const std.ArrayList(GenerationType), ref: EntityRef) bool {
    if (ref.id >= generations.items.len) return false;
    return generations.items[ref.id] == ref.gen;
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
