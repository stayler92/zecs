const std = @import("std");
const builtin = @import("builtin");
const constants = @import("entity/constants.zig");
const EntityIdType = constants.EntityIdType;
const GenerationType = constants.GenerationType;
const StoreKind = @import("store/store_kind.zig").StoreKind;
const group_mod = @import("group/group.zig");
const log = @import("log.zig");

const FieldAttrs = @typeInfo(@FieldType(std.builtin.Type.Struct, "field_attrs")).pointer.child;

/// Errors returned by `Snapshot.restore`.
pub const SnapshotRestoreError = error{
    OutOfMemory,
    EmptySnapshot,
};

// ---------------------------------------------------------------------------
// Comptime validation for World.Snapshot(options)
// ---------------------------------------------------------------------------

fn isContainerType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

/// Returns true if `T` (or any by-value nested struct/union/array/optional
/// field inside `T`) declares a `deinit` function.
pub fn hasDeinitRecursive(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |opt| hasDeinitRecursive(opt.child),
        .array => |arr| hasDeinitRecursive(arr.child),
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "deinit") and @typeInfo(@TypeOf(T.deinit)) == .@"fn") {
                break :blk true;
            }
            inline for (info.field_types) |FType| {
                if (hasDeinitRecursive(FType)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => |info| blk: {
            if (@hasDecl(T, "deinit") and @typeInfo(@TypeOf(T.deinit)) == .@"fn") {
                break :blk true;
            }
            inline for (info.field_types) |FType| {
                if (hasDeinitRecursive(FType)) break :blk true;
            }
            break :blk false;
        },
        .@"enum", .@"opaque" => @hasDecl(T, "deinit") and @typeInfo(@TypeOf(T.deinit)) == .@"fn",
        else => false,
    };
}

fn validateFieldTagTupleMessage(
    comptime tuple_val: anytype,
    comptime option_name: []const u8,
) ?[]const u8 {
    const info = @typeInfo(@TypeOf(tuple_val));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        return "World.Snapshot: ." ++ option_name ++ " must be a tuple of enum literals, e.g. .{ .field }";
    }
    const fnames = info.@"struct".field_names;
    var seen: [fnames.len][]const u8 = undefined;
    inline for (fnames, 0..) |tf, i| {
        const elem = @field(tuple_val, tf);
        if (@typeInfo(@TypeOf(elem)) != .enum_literal) {
            return "World.Snapshot: ." ++ option_name ++ " elements must be enum literals, e.g. .{ .field }";
        }
        const tag = @tagName(elem);
        for (seen[0..i]) |prev| {
            if (std.mem.eql(u8, prev, tag)) {
                return "World.Snapshot: duplicate field '" ++ tag ++ "' in ." ++ option_name;
            }
        }
        seen[i] = tag;
    }
    return null;
}

fn extractTagTuple(comptime tuple_val: anytype) []const []const u8 {
    const fnames = @typeInfo(@TypeOf(tuple_val)).@"struct".field_names;
    if (fnames.len == 0) return &.{};
    var names: [fnames.len][]const u8 = undefined;
    inline for (fnames, 0..) |tf, i| {
        names[i] = @tagName(@field(tuple_val, tf));
    }
    const frozen = names;
    return &frozen;
}

fn containsName(comptime haystack: []const []const u8, comptime needle: []const u8) bool {
    inline for (haystack) |item| {
        if (comptime std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Returns a human-readable error message if `options` is invalid for
/// `(Stores, Groups)`, else `null`. Used by `World.Snapshot` via
/// `@compileError` and tested directly in unit tests.
pub fn validateSnapshotOptionsMessage(
    comptime Stores: type,
    comptime Groups: type,
    comptime options: anytype,
) ?[]const u8 {
    const OptsType = @TypeOf(options);
    const opt_info = @typeInfo(OptsType);
    if (opt_info != .@"struct") {
        return "World.Snapshot options must be a struct literal, e.g. .{} or .{ .singletons = .{ .game_state } }";
    }
    if (opt_info.@"struct".is_tuple and opt_info.@"struct".field_names.len > 0) {
        return "World.Snapshot options must be a named-field struct literal (.singletons / .exclude_stores) or .{}";
    }

    const store_count = @typeInfo(Stores).@"struct".field_names.len;
    @setEvalBranchQuota(@intCast(@min(
        @as(u64, 20_000) + @as(u64, store_count + 1) * @as(u64, store_count + 1) * 64,
        std.math.maxInt(u32),
    )));

    inline for (opt_info.@"struct".field_names) |opt_name| {
        if (!std.mem.eql(u8, opt_name, "singletons") and !std.mem.eql(u8, opt_name, "exclude_stores")) {
            return "World.Snapshot: unknown option '" ++ opt_name ++ "'; expected .singletons or .exclude_stores";
        }
    }

    if (@hasField(OptsType, "singletons")) {
        if (validateFieldTagTupleMessage(options.singletons, "singletons")) |msg| return msg;
        const s_names = extractTagTuple(options.singletons);
        inline for (s_names) |sname| {
            if (!@hasField(Stores, sname)) {
                return "World.Snapshot: unknown .singletons field '" ++ sname ++ "'";
            }
            const FType = @FieldType(Stores, sname);
            if (!@hasDecl(FType, "store_kind") or FType.store_kind != StoreKind.singleton) {
                return "World.Snapshot: .singletons field '" ++ sname ++ "' is not a Singleton(T)";
            }
            if (hasDeinitRecursive(FType.Elem)) {
                return "World.Snapshot: opted-in singleton '" ++ sname ++ "' (" ++ @typeName(FType.Elem) ++ ") declares deinit and cannot be shallow-copied in a snapshot";
            }
        }
    }

    var excluded_names: []const []const u8 = &.{};
    if (@hasField(OptsType, "exclude_stores")) {
        if (validateFieldTagTupleMessage(options.exclude_stores, "exclude_stores")) |msg| return msg;
        excluded_names = extractTagTuple(options.exclude_stores);
        inline for (excluded_names) |ename| {
            if (!@hasField(Stores, ename)) {
                return "World.Snapshot: unknown .exclude_stores field '" ++ ename ++ "'";
            }
            const FType = @FieldType(Stores, ename);
            if (!@hasDecl(FType, "store_kind") or FType.store_kind != StoreKind.entity_store) {
                return "World.Snapshot: .exclude_stores field '" ++ ename ++ "' is not an entity store (SparseSet(T))";
            }
        }
    }

    // Enforce that no FullOwning group is partially split across included/excluded stores.
    const g_info = @typeInfo(Groups).@"struct";
    inline for (g_info.field_names, g_info.field_types) |gname, GType| {
        var excluded_in_group: usize = 0;
        inline for (GType.owned_fields) |owned_name| {
            if (containsName(excluded_names, owned_name)) {
                excluded_in_group += 1;
            }
        }
        if (excluded_in_group > 0 and excluded_in_group < GType.owned_fields.len) {
            return "World.Snapshot: .exclude_stores partially excludes FullOwning group '" ++ gname ++ "'; exclude either all or none of its owned stores";
        }
    }

    return null;
}

pub fn validateSnapshotOptions(
    comptime Stores: type,
    comptime Groups: type,
    comptime options: anytype,
) void {
    if (comptime validateSnapshotOptionsMessage(Stores, Groups, options)) |msg| {
        @compileError(msg);
    }
}

// ---------------------------------------------------------------------------
// Dense-only store snapshot & WorldSnapshot
// ---------------------------------------------------------------------------

/// Dense-only snapshot storage for a single `SparseSet(T)`.
/// Stores flat `entity_ids` and `values` arrays without any sparse pages,
/// making steady-state `capture` pure contiguous `@memcpy` with zero sparse
/// overhead and zero payload heap bytes for ZST components.
pub fn DenseStoreSnapshot(comptime T: type) type {
    const is_zst = @sizeOf(T) == 0;

    return struct {
        const Self = @This();

        var zst_dummy: T = undefined;

        entity_ids: std.ArrayList(EntityIdType) = .empty,
        values_storage: if (is_zst) void else std.ArrayList(T) = if (is_zst) {} else .empty,

        pub const empty: Self = .{};

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.entity_ids.deinit(allocator);
            if (!is_zst) self.values_storage.deinit(allocator);
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.entity_ids.clearRetainingCapacity();
            if (!is_zst) self.values_storage.clearRetainingCapacity();
        }

        pub fn ensureTotalCapacity(self: *Self, allocator: std.mem.Allocator, cap: usize) std.mem.Allocator.Error!void {
            try self.entity_ids.ensureTotalCapacity(allocator, cap);
            if (!is_zst) try self.values_storage.ensureTotalCapacity(allocator, cap);
        }

        pub fn count(self: *const Self) usize {
            return self.entity_ids.items.len;
        }

        pub fn entities(self: *const Self) []const EntityIdType {
            return self.entity_ids.items;
        }

        pub fn values(self: *const Self) []const T {
            if (is_zst) {
                const ptr: [*]const T = @ptrCast(&zst_dummy);
                return ptr[0..self.entity_ids.items.len];
            }
            return self.values_storage.items;
        }

        pub fn copyAssumeCapacity(
            self: *Self,
            src_entities: []const EntityIdType,
            src_values: []const T,
        ) void {
            std.debug.assert(src_entities.len == src_values.len);
            std.debug.assert(self.entity_ids.capacity >= src_entities.len);
            if (!is_zst) std.debug.assert(self.values_storage.capacity >= src_values.len);

            self.entity_ids.items.len = src_entities.len;
            if (src_entities.len > 0) {
                @memcpy(self.entity_ids.items, src_entities);
                if (!is_zst) {
                    self.values_storage.items.len = src_values.len;
                    @memcpy(self.values_storage.items, src_values);
                }
            } else {
                if (!is_zst) self.values_storage.items.len = 0;
            }
        }
    };
}

fn collectIncludedEntityStoreNames(
    comptime Stores: type,
    comptime excluded_names: []const []const u8,
) []const []const u8 {
    const s_info = @typeInfo(Stores).@"struct";
    comptime var count: usize = 0;
    inline for (s_info.field_names, s_info.field_types) |fname, FType| {
        if (comptime FType.store_kind == StoreKind.entity_store and !containsName(excluded_names, fname)) {
            count += 1;
        }
    }
    if (count == 0) return &.{};
    var names: [count][]const u8 = undefined;
    comptime var idx: usize = 0;
    inline for (s_info.field_names, s_info.field_types) |fname, FType| {
        if (comptime FType.store_kind == StoreKind.entity_store and !containsName(excluded_names, fname)) {
            names[idx] = fname;
            idx += 1;
        }
    }
    const frozen = names;
    return &frozen;
}

fn buildDenseStoresType(comptime Stores: type, comptime included_names: []const []const u8) type {
    if (included_names.len == 0) return struct {};
    var names: [included_names.len][]const u8 = undefined;
    var types: [included_names.len]type = undefined;
    const attrs: [included_names.len]FieldAttrs = @splat(.{});
    inline for (included_names, 0..) |fname, i| {
        names[i] = fname;
        types[i] = DenseStoreSnapshot(@FieldType(Stores, fname).Elem);
    }
    return @Struct(.auto, null, &names, &types, &attrs);
}

fn buildSingletonValuesType(comptime Stores: type, comptime singleton_names: []const []const u8) type {
    if (singleton_names.len == 0) return struct {};
    var names: [singleton_names.len][]const u8 = undefined;
    var types: [singleton_names.len]type = undefined;
    const attrs: [singleton_names.len]FieldAttrs = @splat(.{});
    inline for (singleton_names, 0..) |fname, i| {
        names[i] = fname;
        types[i] = @FieldType(Stores, fname).Elem;
    }
    return @Struct(.auto, null, &names, &types, &attrs);
}

fn initEmptyDenseStores(comptime DenseStores: type, comptime included_names: []const []const u8) DenseStores {
    var out: DenseStores = undefined;
    inline for (included_names) |fname| {
        @field(out, fname) = .empty;
    }
    return out;
}

/// Unmanaged, unpinned, dense-only snapshot container for `WorldType`.
///
/// Created via `MyWorld.Snapshot(options)`:
/// - Default `MyWorld.Snapshot(.{})` captures the entity registry, all
///   `.entity_store` fields in exact dense order, and all `FullOwning` group
///   sizes, while excluding all `.singleton` fields.
/// - `.singletons = .{ .game_state, ... }` opts in POD `.singleton` fields
///   (comptime-checked to reject any `deinit`-declaring resource type).
/// - `.exclude_stores = .{ .cache, ... }` opts out derived `.entity_store`
///   fields (cleared retaining capacity on `restore`; partial `FullOwning`
///   group splits are rejected at compile time).
pub fn WorldSnapshot(comptime WorldType: type, comptime options: anytype) type {
    const Stores = WorldType.StoresType;
    const Groups = WorldType.GroupsType;

    comptime validateSnapshotOptions(Stores, Groups, options);

    const OptsType = @TypeOf(options);
    const singleton_names: []const []const u8 = comptime if (@hasField(OptsType, "singletons"))
        extractTagTuple(options.singletons)
    else
        &.{};
    const excluded_store_names: []const []const u8 = comptime if (@hasField(OptsType, "exclude_stores"))
        extractTagTuple(options.exclude_stores)
    else
        &.{};
    const included_store_names = comptime collectIncludedEntityStoreNames(Stores, excluded_store_names);

    const DenseStores = buildDenseStoresType(Stores, included_store_names);
    const SingletonValues = buildSingletonValuesType(Stores, singleton_names);

    const g_info = @typeInfo(Groups).@"struct";
    const num_groups = g_info.field_names.len;

    const GroupSizesType = if (num_groups > 0) [num_groups]usize else void;

    return struct {
        const Self = @This();
        pub const RestoreError = SnapshotRestoreError;
        pub const TargetWorld = WorldType;

        captured: bool = false,
        next_entity: EntityIdType = 0,
        generations: std.ArrayList(GenerationType) = .empty,
        recycled: std.ArrayList(EntityIdType) = .empty,
        stores: DenseStores = initEmptyDenseStores(DenseStores, included_store_names),
        singletons: SingletonValues = undefined,
        group_sizes: GroupSizesType = if (num_groups > 0) @splat(0) else {},

        pub const empty: Self = .{};

        fn isGroupExcluded(comptime group_idx: usize) bool {
            const first_owned = g_info.field_types[group_idx].owned_fields[0];
            return containsName(excluded_store_names, first_owned);
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.generations.deinit(allocator);
            self.recycled.deinit(allocator);
            inline for (included_store_names) |fname| {
                @field(self.stores, fname).deinit(allocator);
            }
            self.captured = false;
        }

        pub fn isCaptured(self: *const Self) bool {
            return self.captured;
        }

        /// Reset this snapshot to uncaptured while retaining all heap buffer
        /// capacities for zero-allocation reuse.
        pub fn clearRetainingCapacity(self: *Self) void {
            self.captured = false;
            self.next_entity = 0;
            self.generations.clearRetainingCapacity();
            self.recycled.clearRetainingCapacity();
            inline for (included_store_names) |fname| {
                @field(self.stores, fname).clearRetainingCapacity();
            }
            if (comptime num_groups > 0) {
                self.group_sizes = @splat(0);
            }
        }

        /// Capture a dense-only snapshot from `*const WorldType`.
        ///
        /// - Asserts `!world.reservations_active` and zero drift on included
        ///   `FullOwning` groups in runtime-safe builds.
        /// - Allocates zero sparse pages; steady-state re-capture into a warm
        ///   snapshot performs zero heap allocations.
        /// - Strong OOM safety: on allocation failure, any previously captured
        ///   snapshot state remains completely unchanged.
        pub fn capture(
            self: *Self,
            allocator: std.mem.Allocator,
            world: *const WorldType,
        ) std.mem.Allocator.Error!void {
            std.debug.assert(!world.reservations_active);
            if (comptime num_groups > 0) {
                inline for (0..num_groups) |gi| {
                    if (comptime !isGroupExcluded(gi)) {
                        world.groups.assertNoGroupDrift(&world.stores, gi);
                    }
                }
            }

            // Reserve phase: all fallible allocations before any logical mutation.
            try self.generations.ensureTotalCapacity(allocator, world.generations.items.len);
            try self.recycled.ensureTotalCapacity(allocator, world.recycled.items.len);
            inline for (included_store_names) |fname| {
                try @field(self.stores, fname).ensureTotalCapacity(
                    allocator,
                    @field(world.stores, fname).count(),
                );
            }

            // Commit phase: infallible pure @memcpy + value copies.
            self.next_entity = world.next_entity;
            self.generations.items.len = world.generations.items.len;
            if (world.generations.items.len > 0) {
                @memcpy(self.generations.items, world.generations.items);
            }
            self.recycled.items.len = world.recycled.items.len;
            if (world.recycled.items.len > 0) {
                @memcpy(self.recycled.items, world.recycled.items);
            }

            inline for (included_store_names) |fname| {
                const src = &@field(world.stores, fname);
                @field(self.stores, fname).copyAssumeCapacity(src.entities(), src.values());
            }

            inline for (singleton_names) |fname| {
                @field(self.singletons, fname) = @field(world.stores, fname).get().*;
            }

            if (comptime num_groups > 0) {
                inline for (0..num_groups) |gi| {
                    self.group_sizes[gi] = if (comptime isGroupExcluded(gi)) 0 else world.groups.sizes[gi];
                }
            }

            self.captured = true;
            log.trace(.world, "Snapshot.capture: next_entity={d}, recycled={d}, included_stores={d}", .{
                self.next_entity,
                self.recycled.items.len,
                included_store_names.len,
            });
        }

        /// Atomically restore `world` to this captured snapshot state.
        ///
        /// - Returns `error.EmptySnapshot` without mutating `world` if this
        ///   snapshot has not been captured.
        /// - Asserts `!world.reservations_active` in runtime-safe builds.
        /// - Restores exact `next_entity`, `generations`, `recycled` LIFO order,
        ///   dense store order, included `FullOwning` group sizes (zero drift,
        ///   no `syncGroups()` re-partitioning), and opted-in POD singletons.
        /// - Clears all `.exclude_stores` `.entity_store`s retaining capacity
        ///   and resets fully-excluded `FullOwning` groups to size `0`.
        /// - Leaves all non-opted-in `.singleton` stores untouched.
        /// - Strong OOM safety: reserves all world capacities and sparse pages
        ///   before mutating any logical world state.
        pub fn restore(self: *const Self, world: *WorldType) RestoreError!void {
            std.debug.assert(!world.reservations_active);
            if (!self.captured) return error.EmptySnapshot;

            // Reserve phase: all fallible allocations before any logical mutation.
            try world.generations.ensureTotalCapacity(world.allocator, self.generations.items.len);
            try world.recycled.ensureTotalCapacity(world.allocator, self.recycled.items.len);
            inline for (included_store_names) |fname| {
                try @field(world.stores, fname).reserveForDenseEntities(
                    world.allocator,
                    @field(self.stores, fname).entities(),
                );
            }

            // Commit phase: infallible.
            world.next_entity = self.next_entity;
            world.generations.items.len = self.generations.items.len;
            if (self.generations.items.len > 0) {
                @memcpy(world.generations.items, self.generations.items);
            }
            world.recycled.items.len = self.recycled.items.len;
            if (self.recycled.items.len > 0) {
                @memcpy(world.recycled.items, self.recycled.items);
            }

            inline for (included_store_names) |fname| {
                const snap_store = &@field(self.stores, fname);
                @field(world.stores, fname).commitDenseReplaceAssumeCapacity(
                    snap_store.entities(),
                    snap_store.values(),
                );
            }

            inline for (excluded_store_names) |fname| {
                @field(world.stores, fname).clearRetainingCapacity();
            }

            inline for (singleton_names) |fname| {
                @field(world.stores, fname).set(@field(self.singletons, fname));
            }

            if (comptime num_groups > 0) {
                inline for (0..num_groups) |gi| {
                    world.groups.sizes[gi] = if (comptime isGroupExcluded(gi)) 0 else self.group_sizes[gi];
                    world.groups.recordGroupVersions(&world.stores, gi);
                }
            }

            log.debug(.world, "Snapshot.restore: restored next_entity={d}, recycled={d}", .{
                self.next_entity,
                self.recycled.items.len,
            });
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const World = @import("world.zig").World;
const SparseSet = @import("store/sparse_set.zig").SparseSet;
const Singleton = @import("store/singleton.zig").Singleton;
const EventQueue = @import("event/event_queue.zig").EventQueue;
const Commands = @import("command/commands.zig").Commands;
const Schedule = @import("schedule/schedule.zig").Schedule;
const stage = @import("schedule/schedule.zig").stage;
const access = @import("schedule/access.zig");
const FullOwning = group_mod.FullOwning;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const Cache = struct { cell: u32 };
const ActiveTag = struct {};

const PodGameState = struct {
    tick: u64 = 0,
    score: u32 = 0,
    label: []const u8 = "default",
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(1),
};

const OwnedResource = struct {
    buf: std.ArrayList(u8) = .empty,
    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }
};

const NestedOwnedWrapper = struct {
    inner: std.ArrayList(u32) = .empty,
};

const NestedArrayOwned = struct {
    queues: [2]EventQueue(u32) = .{ .empty, .empty },
};

const ValidationStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    cache: SparseSet(Cache),
    active: SparseSet(ActiveTag),
    game_state: Singleton(PodGameState),
    maybe_seed: Singleton(?u64),
    events: Singleton(EventQueue(u32)),
    owned: Singleton(OwnedResource),
    maybe_owned: Singleton(?OwnedResource),
    nested_owned: Singleton(NestedOwnedWrapper),
    nested_array_owned: Singleton(NestedArrayOwned),
};

const ValidationGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
};

test "Snapshot validation - accepts empty, POD singletons, and valid exclude_stores" {
    try testing.expect(comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{}) == null);
    try testing.expect(comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{
        .singletons = .{ .game_state, .maybe_seed },
    }) == null);
    try testing.expect(comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{
        .singletons = .{.game_state},
        .exclude_stores = .{.cache},
    }) == null);
    // Excluding an entire FullOwning group is valid.
    try testing.expect(comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{
        .exclude_stores = .{ .pos, .vel },
    }) == null);
}

test "Snapshot validation - rejects unknown option keys, tuple options, unknown fields, wrong kinds, and duplicates" {
    // Unknown option key
    const bad_key = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singleton = .{.game_state} });
    try testing.expect(bad_key != null);
    try testing.expect(std.mem.indexOf(u8, bad_key.?, "unknown option") != null);

    // Non-empty tuple options
    const bad_tuple = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{.game_state});
    try testing.expect(bad_tuple != null);

    // Unknown field in .singletons
    const bad_s = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.nope} });
    try testing.expect(bad_s != null);
    try testing.expect(std.mem.indexOf(u8, bad_s.?, "unknown .singletons") != null);

    // Entity store placed in .singletons
    const wrong_s = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.pos} });
    try testing.expect(wrong_s != null);
    try testing.expect(std.mem.indexOf(u8, wrong_s.?, "not a Singleton") != null);

    // Singleton placed in .exclude_stores
    const wrong_e = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .exclude_stores = .{.game_state} });
    try testing.expect(wrong_e != null);
    try testing.expect(std.mem.indexOf(u8, wrong_e.?, "not an entity store") != null);

    // Unknown field in .exclude_stores
    const bad_e = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .exclude_stores = .{.missing} });
    try testing.expect(bad_e != null);
    try testing.expect(std.mem.indexOf(u8, bad_e.?, "unknown .exclude_stores") != null);

    // Duplicate tags
    const dup_s = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{ .game_state, .game_state } });
    try testing.expect(dup_s != null);
    try testing.expect(std.mem.indexOf(u8, dup_s.?, "duplicate") != null);

    const dup_e = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .exclude_stores = .{ .cache, .cache } });
    try testing.expect(dup_e != null);
    try testing.expect(std.mem.indexOf(u8, dup_e.?, "duplicate") != null);
}

test "Snapshot validation - rejects partial FullOwning group split" {
    const split_pos = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .exclude_stores = .{.pos} });
    try testing.expect(split_pos != null);
    try testing.expect(std.mem.indexOf(u8, split_pos.?, "partially excludes FullOwning group 'movers'") != null);

    const split_vel = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .exclude_stores = .{.vel} });
    try testing.expect(split_vel != null);
    try testing.expect(std.mem.indexOf(u8, split_vel.?, "partially excludes FullOwning group 'movers'") != null);
}

test "Snapshot validation - rejects deinit-declaring singletons including optionals and nested fields" {
    const bad_events = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.events} });
    try testing.expect(bad_events != null);
    try testing.expect(std.mem.indexOf(u8, bad_events.?, "declares deinit") != null);

    const bad_owned = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.owned} });
    try testing.expect(bad_owned != null);
    try testing.expect(std.mem.indexOf(u8, bad_owned.?, "declares deinit") != null);

    const bad_opt = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.maybe_owned} });
    try testing.expect(bad_opt != null);
    try testing.expect(std.mem.indexOf(u8, bad_opt.?, "declares deinit") != null);

    const bad_nested = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.nested_owned} });
    try testing.expect(bad_nested != null);
    try testing.expect(std.mem.indexOf(u8, bad_nested.?, "declares deinit") != null);

    const bad_arr = comptime validateSnapshotOptionsMessage(ValidationStores, ValidationGroups, .{ .singletons = .{.nested_array_owned} });
    try testing.expect(bad_arr != null);
    try testing.expect(std.mem.indexOf(u8, bad_arr.?, "declares deinit") != null);
}

const FxPos = struct { x: f32, y: f32 };
const FxLife = struct { ttl: u16 };
const Lifetime = struct { ticks: u16 };

const RollbackStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    life: SparseSet(Lifetime),
    active: SparseSet(ActiveTag),
    cache: SparseSet(Cache),
    fx_pos: SparseSet(FxPos),
    fx_life: SparseSet(FxLife),
    game_state: Singleton(PodGameState),
    events: Singleton(EventQueue(u32)),
    net_log: Singleton(std.ArrayList(u32)),
};

const RollbackGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
    fx: FullOwning(.{ .fx_pos, .fx_life }),
};

const RollbackWorld = World(.{ .stores = RollbackStores, .groups = RollbackGroups });

test "Snapshot - empty uncaptured returns EmptySnapshot, captured empty world restores cleanly" {
    const Snap = RollbackWorld.Snapshot(.{ .singletons = .{.game_state} });

    // Dense-only storage: no sparse pages field, ZST store uses void values_storage
    try testing.expect(!@hasField(DenseStoreSnapshot(Pos), "pages"));
    try testing.expectEqual(void, @FieldType(DenseStoreSnapshot(ActiveTag), "values_storage"));

    var failing_zero = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var uncaptured: Snap = .empty;
    defer uncaptured.deinit(failing_zero.allocator());
    try testing.expect(!uncaptured.isCaptured());

    var world = RollbackWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.spawn(.{
        .pos = .{ .x = 5, .y = 6 },
        .vel = .{ .dx = 1, .dy = 2 },
        .active = .{},
    });
    world.stores.game_state.getMut().score = 42;

    // Restoring uncaptured snapshot fails with error.EmptySnapshot without mutating world
    try testing.expectError(error.EmptySnapshot, uncaptured.restore(&world));
    try testing.expect(world.isAlive(e0));
    try testing.expectEqual(@as(u32, 42), world.stores.game_state.get().score);
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));

    // Capturing a genuinely empty world marks isCaptured() == true and restores back to empty
    var empty_world = RollbackWorld.init(testing.allocator);
    defer empty_world.deinit();
    empty_world.stores.game_state.getMut().score = 7;

    var captured_empty: Snap = .empty;
    defer captured_empty.deinit(testing.allocator);
    try captured_empty.capture(testing.allocator, &empty_world);
    try testing.expect(captured_empty.isCaptured());

    try captured_empty.restore(&world);
    try testing.expectEqual(@as(EntityIdType, 0), world.entityRegistry().next_entity);
    try testing.expect(!world.isAlive(e0));
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), world.stores.active.count());
    try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
    try testing.expectEqual(@as(u32, 7), world.stores.game_state.get().score);

    // clearRetainingCapacity marks uncaptured again
    captured_empty.clearRetainingCapacity();
    try testing.expect(!captured_empty.isCaptured());
    try testing.expectError(error.EmptySnapshot, captured_empty.restore(&world));
}

test "Snapshot - deterministic multi-tick rollback with Schedule, Commands, Groups, ZSTs, and singletons" {
    const MoveSystem = struct {
        pub fn run(
            movers: access.Group(.movers, .{ .pos = access.Write(Pos), .vel = access.Read(Vel) }),
            state: access.WriteSingleton(PodGameState),
        ) void {
            const g = movers.groupSlice();
            for (g.pos, g.vel) |*p, v| {
                p.x += v.dx;
                p.y += v.dy;
            }
            state.getMut().tick += 1;
            state.getMut().score +%= state.getMut().prng.random().intRangeAtMost(u32, 1, 10);
        }
    };

    const LifecycleSystem = struct {
        pub fn run(
            entities: access.Entities,
            life: access.Write(Lifetime),
            state: access.ReadSingleton(PodGameState),
            events: access.EventWriter(u32),
            cmds: *Commands(RollbackStores),
        ) !void {
            for (life.entities(), life.valuesMut()) |eid, *l| {
                if (l.ticks == 0) {
                    try cmds.destroy(entities.ref(eid).?);
                    try events.push(eid);
                } else {
                    l.ticks -= 1;
                }
            }
            if ((state.get().tick % 2) == 1) {
                _ = try cmds.spawnWithBundle(.{
                    .pos = .{ .x = @as(f32, @floatFromInt(state.get().tick)), .y = 0 },
                    .vel = .{ .dx = 1.5, .dy = -0.5 },
                    .life = .{ .ticks = 2 },
                    .active = .{},
                });
            }
        }
    };

    const SimSched = Schedule(RollbackWorld, void, .{
        stage(.sim, .{MoveSystem}),
        stage(.lifecycle, .{LifecycleSystem}),
    });

    const Snap = RollbackWorld.Snapshot(.{ .singletons = .{.game_state} });

    var world = RollbackWorld.init(testing.allocator);
    defer world.deinit();
    var sched = try SimSched.init(testing.allocator);
    defer sched.deinit();

    // Seed initial entities including a recycled slot so LIFO recycling is exercised
    _ = try world.spawn(.{
        .pos = .{ .x = 0, .y = 0 },
        .vel = .{ .dx = 2, .dy = 3 },
        .life = .{ .ticks = 3 },
        .active = .{},
    });
    const doomed = try world.spawn(.{ .pos = .{ .x = 9, .y = 9 } });
    _ = try world.spawn(.{
        .pos = .{ .x = 10, .y = 20 },
        .vel = .{ .dx = -1, .dy = 1 },
        .life = .{ .ticks = 1 },
    });
    try world.destroyEntity(doomed);

    world.stores.game_state.set(.{
        .tick = 0,
        .score = 100,
        .label = "match-1",
        .prng = std.Random.DefaultPrng.init(0xCAFEBABE),
    });

    // Capture tick 0 from *const World
    var snap_t0: Snap = .empty;
    defer snap_t0.deinit(testing.allocator);
    const const_world: *const RollbackWorld = &world;
    try snap_t0.capture(testing.allocator, const_world);

    // Advance 5 deterministic ticks and capture reference tick-5 snapshot
    for (0..5) |_| try sched.runSingleThreaded(&world, {});
    var ref_t5: Snap = .empty;
    defer ref_t5.deinit(testing.allocator);
    try ref_t5.capture(testing.allocator, &world);

    // Record non-opted-in singletons and advance 4 divergent ticks
    try world.stores.net_log.getMut().append(testing.allocator, 777);
    const events_before_rollback = world.stores.events.get().len();
    for (0..4) |_| try sched.runSingleThreaded(&world, {});
    const events_after_diverge = world.stores.events.get().len();
    try testing.expect(events_after_diverge >= events_before_rollback);
    try testing.expect(world.stores.game_state.get().tick == 9);

    // Rollback to tick 0 via *const Snapshot (repeatedly testable)
    const const_snap_t0: *const Snap = &snap_t0;
    try const_snap_t0.restore(&world);

    // Non-opted-in singletons (EventQueue + ArrayList) MUST remain untouched across rollback
    try testing.expectEqual(events_after_diverge, world.stores.events.get().len());
    try testing.expectEqualSlices(u32, &.{777}, world.stores.net_log.get().items);
    try testing.expectEqual(@as(u64, 0), world.stores.game_state.get().tick);
    try testing.expectEqual(@as(u32, 100), world.stores.game_state.get().score);
    try testing.expect(!world.hasGroupDrift(.movers));

    // Re-simulate the exact same 5 ticks and verify bit-for-bit parity with ref_t5
    for (0..5) |_| try sched.runSingleThreaded(&world, {});

    try testing.expectEqual(ref_t5.next_entity, world.entityRegistry().next_entity);
    try testing.expectEqualSlices(GenerationType, ref_t5.generations.items, world.entityRegistry().generations);
    try testing.expectEqualSlices(EntityIdType, ref_t5.recycled.items, world.entityRegistry().recycled);
    try testing.expectEqualSlices(EntityIdType, ref_t5.stores.pos.entities(), world.stores.pos.entities());
    try testing.expectEqualSlices(Pos, ref_t5.stores.pos.values(), world.stores.pos.values());
    try testing.expectEqualSlices(EntityIdType, ref_t5.stores.vel.entities(), world.stores.vel.entities());
    try testing.expectEqualSlices(Vel, ref_t5.stores.vel.values(), world.stores.vel.values());
    try testing.expectEqualSlices(EntityIdType, ref_t5.stores.life.entities(), world.stores.life.entities());
    try testing.expectEqualSlices(Lifetime, ref_t5.stores.life.values(), world.stores.life.values());
    try testing.expectEqualSlices(EntityIdType, ref_t5.stores.active.entities(), world.stores.active.entities());
    try testing.expectEqual(ref_t5.group_sizes[0], world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
    try testing.expectEqual(ref_t5.singletons.game_state.tick, world.stores.game_state.get().tick);
    try testing.expectEqual(ref_t5.singletons.game_state.score, world.stores.game_state.get().score);
    try testing.expectEqual(ref_t5.singletons.game_state.prng.s, world.stores.game_state.get().prng.s);

    // Restoring from the same *const Snapshot a second time works identically
    try const_snap_t0.restore(&world);
    try testing.expectEqual(@as(u64, 0), world.stores.game_state.get().tick);
    try testing.expectEqual(@as(u32, 100), world.stores.game_state.get().score);
}

test "Snapshot - warm rollback ring performs zero allocations on capture and restore" {
    const Snap = RollbackWorld.Snapshot(.{ .singletons = .{.game_state} });

    var ring: [4]Snap = @splat(.empty);
    defer for (&ring) |*s| s.deinit(testing.allocator);

    var world = RollbackWorld.init(testing.allocator);
    defer world.deinit();

    // Pre-populate and warm all 4 ring slots + world buffers
    var refs: [16]constants.EntityRef = undefined;
    for (&refs, 0..) |*r, i| {
        r.* = try world.spawn(.{
            .pos = .{ .x = @as(f32, @floatFromInt(i)), .y = 0 },
            .vel = .{ .dx = 1, .dy = 2 },
            .active = .{},
        });
    }
    try world.destroyEntity(refs[3]);
    try world.destroyEntity(refs[7]);

    for (&ring) |*s| {
        try s.capture(testing.allocator, &world);
    }

    // Mutate within already-warmed capacities and pages
    world.getComponent(refs[0], .pos).?.x = 999;
    world.stores.game_state.getMut().score = 555;

    // Steady-state capture must allocate zero bytes
    var zero_cap = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try ring[0].capture(zero_cap.allocator(), &world);
    try testing.expectEqual(@as(usize, 0), zero_cap.allocated_bytes);

    // Steady-state restore must also allocate zero bytes
    const orig_alloc = world.allocator;
    var zero_res = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    world.allocator = zero_res.allocator();
    defer world.allocator = orig_alloc;

    try ring[1].restore(&world);
    try testing.expectEqual(@as(usize, 0), zero_res.allocated_bytes);
    try testing.expectEqual(@as(f32, 0), world.getComponent(refs[0], .pos).?.x);
    try testing.expectEqual(@as(u32, 0), world.stores.game_state.get().score);
    try testing.expect(!world.hasGroupDrift(.movers));
}

test "Snapshot - exclude_stores clears ungrouped and full FullOwning group stores on restore with zero drift" {
    const Snap = RollbackWorld.Snapshot(.{
        .singletons = .{.game_state},
        .exclude_stores = .{ .cache, .fx_pos, .fx_life },
    });

    var world = RollbackWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.spawn(.{
        .pos = .{ .x = 1, .y = 2 },
        .vel = .{ .dx = 3, .dy = 4 },
        .cache = .{ .cell = 10 },
        .fx_pos = .{ .x = 5, .y = 6 },
        .fx_life = .{ .ttl = 20 },
    });
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    try testing.expectEqual(@as(usize, 1), world.groupSize(.fx));

    var snap: Snap = .empty;
    defer snap.deinit(testing.allocator);
    try snap.capture(testing.allocator, &world);

    // Spawn post-capture entity in excluded stores (will be out-of-bounds after registry rollback)
    const e1 = try world.spawn(.{
        .cache = .{ .cell = 99 },
        .fx_pos = .{ .x = 50, .y = 60 },
        .fx_life = .{ .ttl = 5 },
    });
    try testing.expectEqual(@as(usize, 2), world.stores.cache.count());
    try testing.expectEqual(@as(usize, 2), world.groupSize(.fx));
    const cache_cap_before = world.stores.cache.capacity();

    try snap.restore(&world);

    // Included stores and movers group restored cleanly
    try testing.expect(world.isAlive(e0));
    try testing.expect(!world.isAlive(e1));
    try testing.expectEqual(@as(EntityIdType, 1), world.entityRegistry().next_entity);
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));

    // Excluded stores cleared retaining capacity; excluded fx group reset to 0 with zero drift
    try testing.expectEqual(@as(usize, 0), world.stores.cache.count());
    try testing.expectEqual(cache_cap_before, world.stores.cache.capacity());
    try testing.expectEqual(@as(usize, 0), world.stores.fx_pos.count());
    try testing.expectEqual(@as(usize, 0), world.stores.fx_life.count());
    try testing.expectEqual(@as(usize, 0), world.groupSize(.fx));
    try testing.expect(!world.hasGroupDrift(.fx));
}

test "Snapshot - capture maintains strong OOM atomicity" {
    const Snap = RollbackWorld.Snapshot(.{ .singletons = .{.game_state} });

    var world_a = RollbackWorld.init(testing.allocator);
    defer world_a.deinit();
    _ = try world_a.spawn(.{ .pos = .{ .x = 1, .y = 1 }, .vel = .{ .dx = 1, .dy = 1 }, .active = .{} });
    world_a.stores.game_state.getMut().score = 111;

    var world_b = RollbackWorld.init(testing.allocator);
    defer world_b.deinit();
    for (0..12) |i| {
        const r = try world_b.spawn(.{
            .pos = .{ .x = @as(f32, @floatFromInt(i)), .y = 2 },
            .vel = .{ .dx = 3, .dy = 4 },
            .life = .{ .ticks = 5 },
            .active = .{},
        });
        if (i % 3 == 0) try world_b.destroyEntity(r);
    }
    world_b.stores.game_state.getMut().score = 222;

    var oom_count: usize = 0;
    var succeeded = false;
    for (0..32) |fail_after| {
        var snap: Snap = .empty;
        defer snap.deinit(testing.allocator);

        // Seed snap with world_a first so we verify prior snapshot stays intact on OOM
        try snap.capture(testing.allocator, &world_a);

        var fail_alloc = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_after });
        if (snap.capture(fail_alloc.allocator(), &world_b)) |_| {
            succeeded = true;
            try testing.expectEqual(@as(u32, 222), snap.singletons.game_state.score);
            try testing.expectEqual(world_b.entityRegistry().next_entity, snap.next_entity);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            oom_count += 1;
            try testing.expect(snap.isCaptured());
            try testing.expectEqual(@as(u32, 111), snap.singletons.game_state.score);
            try testing.expectEqual(@as(EntityIdType, 1), snap.next_entity);
            try testing.expectEqual(@as(usize, 1), snap.stores.pos.count());
        }
    }
    try testing.expect(oom_count > 0);
    try testing.expect(succeeded);
}

test "Snapshot - restore maintains strong OOM atomicity across registry, dense arrays, and sparse pages" {
    const Snap = RollbackWorld.Snapshot(.{ .singletons = .{.game_state} });

    // Build a source world with multi-page entity IDs so restore must allocate pages + dense buffers
    var src_world = RollbackWorld.init(testing.allocator);
    defer src_world.deinit();
    const target_n = SparseSet(Pos).PAGE_SIZE + 8;
    var to_destroy: constants.EntityRef = undefined;
    for (0..target_n) |i| {
        const r = try src_world.createEntity();
        if (i == 0 or i == target_n - 1) {
            try src_world.addComponent(r, .pos, .{ .x = @as(f32, @floatFromInt(i)), .y = 7 });
            try src_world.addComponent(r, .vel, .{ .dx = 2, .dy = 3 });
            try src_world.addComponent(r, .active, .{});
        } else if (i == 5) {
            to_destroy = r;
        }
    }
    try src_world.destroyEntity(to_destroy);
    src_world.stores.game_state.getMut().score = 888;

    var snap: Snap = .empty;
    defer snap.deinit(testing.allocator);
    try snap.capture(testing.allocator, &src_world);

    var oom_count: usize = 0;
    var succeeded = false;
    for (0..32) |fail_after| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var dst_world = RollbackWorld.init(failing.allocator());
        defer dst_world.deinit();

        const orig = try dst_world.spawn(.{
            .pos = .{ .x = 42, .y = 43 },
            .vel = .{ .dx = 1, .dy = 1 },
        });
        dst_world.stores.game_state.getMut().score = 333;

        failing.fail_index = failing.alloc_index + fail_after;
        if (snap.restore(&dst_world)) |_| {
            succeeded = true;
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(@as(EntityIdType, target_n), dst_world.entityRegistry().next_entity);
            try testing.expectEqual(@as(u32, 888), dst_world.stores.game_state.get().score);
            try testing.expectEqual(@as(usize, 2), dst_world.groupSize(.movers));
            try testing.expect(!dst_world.hasGroupDrift(.movers));
            break;
        } else |err| {
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(error.OutOfMemory, err);
            oom_count += 1;
            try testing.expectEqual(@as(EntityIdType, 1), dst_world.entityRegistry().next_entity);
            try testing.expect(dst_world.isAlive(orig));
            try testing.expectEqual(@as(f32, 42), dst_world.getComponent(orig, .pos).?.x);
            try testing.expectEqual(@as(u32, 333), dst_world.stores.game_state.get().score);
            try testing.expectEqual(@as(usize, 1), dst_world.groupSize(.movers));
            try testing.expect(!dst_world.hasGroupDrift(.movers));
        }
    }
    try testing.expect(oom_count > 0);
    try testing.expect(succeeded);
}
