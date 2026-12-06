const std = @import("std");
const builtin = @import("builtin");
const EntityIdType = @import("../entity/constants.zig").EntityIdType;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;
const StoreKind = @import("../store/store_kind.zig").StoreKind;
const log = @import("../log.zig");

// ---------------------------------------------------------------------------
// FullOwning — comptime marker for Groups declaration fields
// ---------------------------------------------------------------------------

/// Comptime marker listing Stores field names owned by one full-owning group.
/// Used as the type of a field on a World's `Groups` struct:
///
///   const Groups = struct {
///       movers: FullOwning(.{ .pos, .vel }),
///   };
///
/// Requires ≥2 field names. Exclusive ownership is validated by World.
pub fn FullOwning(comptime field_tuple: anytype) type {
    const names = extractFieldNames(field_tuple);
    if (names.len < 2) {
        @compileError("FullOwning requires at least 2 Stores field names");
    }
    return struct {
        pub const owned_fields: []const []const u8 = names;
        pub const is_full_owning_group = true;
    };
}

fn extractFieldNames(comptime field_tuple: anytype) []const []const u8 {
    const info = @typeInfo(@TypeOf(field_tuple));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("FullOwning expects a tuple of enum literals, e.g. .{ .pos, .vel }");
    }
    const fnames = info.@"struct".field_names;
    var names: [fnames.len][]const u8 = undefined;
    inline for (fnames, 0..) |fname, i| {
        const val = @field(field_tuple, fname);
        names[i] = @tagName(val);
    }
    // Dedup check within one group
    inline for (0..names.len) |i| {
        inline for (i + 1..names.len) |j| {
            if (std.mem.eql(u8, names[i], names[j])) {
                @compileError("FullOwning: duplicate field name '" ++ names[i] ++ "'");
            }
        }
    }
    const frozen = names;
    return &frozen;
}

// ---------------------------------------------------------------------------
// Groups validation (comptime)
// ---------------------------------------------------------------------------

/// Returns an error message if Groups is invalid for Stores, else null.
/// World uses this via `@compileError`; unit tests assert the message text.
pub fn validateGroupsMessage(comptime Stores: type, comptime Groups: type) ?[]const u8 {
    const g_info = @typeInfo(Groups);
    if (g_info != .@"struct") return "Groups must be a struct";

    const max_owned = @typeInfo(Stores).@"struct".field_names.len;
    @setEvalBranchQuota(@intCast(@min(@as(u64, 10_000) + @as(u64, max_owned + 1) * @as(u64, max_owned + 1) * 32, std.math.maxInt(u32))));
    var owned_names: [max_owned][]const u8 = undefined;
    var owned_by: [max_owned][]const u8 = undefined;
    var owned_count: usize = 0;

    inline for (g_info.@"struct".field_names, g_info.@"struct".field_types) |gname, GType| {
        if (!@hasDecl(GType, "is_full_owning_group") or !@hasDecl(GType, "owned_fields")) {
            return "Groups field '" ++ gname ++ "' must be FullOwning(...)";
        }
        const owned = GType.owned_fields;
        if (owned.len < 2) {
            return "FullOwning group '" ++ gname ++ "' requires at least 2 fields";
        }
        inline for (owned) |fname| {
            if (!@hasField(Stores, fname)) {
                return "Group '" ++ gname ++ "' owns unknown Stores field '" ++ fname ++ "'";
            }
            const StoreType = @FieldType(Stores, fname);
            if (!isEntityStoreType(StoreType)) {
                return "Group '" ++ gname ++ "' field '" ++ fname ++ "' must be an entity store (SparseSet(T))";
            }
            var dup = false;
            for (owned_names[0..owned_count], owned_by[0..owned_count]) |oname, ogroup| {
                if (std.mem.eql(u8, oname, fname)) {
                    _ = ogroup;
                    dup = true;
                    break;
                }
            }
            if (dup) {
                return "Stores field '" ++ fname ++ "' owned by more than one group (double-own)";
            }
            if (owned_count >= max_owned) {
                return "internal: owned field count exceeds Stores fields";
            }
            owned_names[owned_count] = fname;
            owned_by[owned_count] = gname;
            owned_count += 1;
        }
    }
    return null;
}

pub fn validateGroups(comptime Stores: type, comptime Groups: type) void {
    if (comptime validateGroupsMessage(Stores, Groups)) |msg| {
        @compileError(msg);
    }
}

fn isEntityStoreType(comptime StoreType: type) bool {
    if (!@hasDecl(StoreType, "store_kind")) return false;
    if (StoreType.store_kind != StoreKind.entity_store) return false;
    if (!@hasDecl(StoreType, "Elem")) return false;
    if (!@hasDecl(StoreType, "swapDense")) return false;
    if (!@hasDecl(StoreType, "indexOf")) return false;
    return true;
}

// ---------------------------------------------------------------------------
// Comptime group lookup helpers
// ---------------------------------------------------------------------------

/// Index of the declared Groups field named `name`, or null.
pub fn findGroupIndexByName(comptime Groups: type, comptime name: []const u8) ?usize {
    const g_names = @typeInfo(Groups).@"struct".field_names;
    inline for (g_names, 0..) |gname, i| {
        if (comptime std.mem.eql(u8, gname, name)) return i;
    }
    return null;
}

/// Index of the group that owns `Stores` field `field_name`, or null if ungrouped.
pub fn findGroupForField(comptime Groups: type, comptime field_name: []const u8) ?usize {
    const g_types = @typeInfo(Groups).@"struct".field_types;
    inline for (g_types, 0..) |GType, gi| {
        inline for (GType.owned_fields) |fname| {
            if (comptime std.mem.eql(u8, fname, field_name)) return gi;
        }
    }
    return null;
}

/// Total number of owned stores across all groups in `Groups`.
pub fn ownedStoreCount(comptime Groups: type) usize {
    const g_types = @typeInfo(Groups).@"struct".field_types;
    comptime var total: usize = 0;
    inline for (g_types) |GType| {
        total += GType.owned_fields.len;
    }
    return total;
}

/// Flat index into `GroupState.versions` for a given `(group_idx, owned_field_idx)`.
pub fn ownedStoreSlot(comptime Groups: type, comptime group_idx: usize, comptime field_idx: usize) usize {
    const g_types = @typeInfo(Groups).@"struct".field_types;
    comptime var offset: usize = 0;
    inline for (g_types[0..group_idx]) |GType| {
        offset += GType.owned_fields.len;
    }
    return offset + field_idx;
}

fn ownedFieldsCollideWithEntities(comptime names: []const []const u8) bool {
    inline for (names) |fname| {
        if (comptime std.mem.eql(u8, fname, "entities")) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// FullOwningGroup view — groupSlice re-derives all prefixes in one size read
// ---------------------------------------------------------------------------

/// Temporary view over a full-owning group. Holds non-owning `*Stores` and
/// a pointer to the group's packed prefix size. `groupSlice` captures size once
/// so every returned dense prefix has the same length.
pub fn FullOwningGroup(comptime Stores: type, comptime Groups: type, comptime group: anytype) type {
    const group_name = @tagName(group);
    if (!@hasField(Groups, group_name)) {
        @compileError("FullOwningGroup: Groups has no field '" ++ group_name ++ "'");
    }
    const Marker = @FieldType(Groups, group_name);
    if (!@hasDecl(Marker, "is_full_owning_group") or !@hasDecl(Marker, "owned_fields")) {
        @compileError("FullOwningGroup: '" ++ group_name ++ "' must be FullOwning(...)");
    }
    const names = Marker.owned_fields;
    if (comptime ownedFieldsCollideWithEntities(names)) {
        @compileError("FullOwningGroup: owned field name 'entities' collides with groupSlice().entities");
    }
    inline for (names) |fname| {
        if (!@hasField(Stores, fname)) {
            @compileError("FullOwningGroup: Stores has no field '" ++ fname ++ "'");
        }
    }

    const Slice = blk: {
        const n_fields = names.len + 1;
        var field_names: [n_fields][]const u8 = undefined;
        var field_types: [n_fields]type = undefined;
        field_names[0] = "entities";
        field_types[0] = []const EntityIdType;
        for (names, 0..) |fname, i| {
            field_names[i + 1] = fname;
            field_types[i + 1] = []@FieldType(Stores, fname).Elem;
        }
        break :blk @Struct(.auto, null, &field_names, &field_types, &@splat(.{}));
    };

    return struct {
        const Self = @This();
        pub const field_names: []const []const u8 = names;

        stores: *Stores,
        size_ptr: *const usize,

        pub fn size(self: Self) usize {
            return self.size_ptr.*;
        }

        /// Packed prefix of every owned store plus immutable entity ids. Size is
        /// read once; all slices have that length. Re-derived each call.
        pub fn groupSlice(self: Self) Slice {
            const n = self.size();
            var out: Slice = undefined;
            const first = &@field(self.stores.*, names[0]);
            const first_entities = first.entities();
            std.debug.assert(n <= first_entities.len);
            out.entities = first_entities[0..n];
            inline for (names) |fname| {
                const store = &@field(self.stores.*, fname);
                const vals = store.valuesMut();
                std.debug.assert(n <= vals.len);
                @field(out, fname) = vals[0..n];
            }
            return out;
        }
    };
}

// ---------------------------------------------------------------------------
// GroupState — pure value metadata + stateless comptime pack/unpack/sync
// ---------------------------------------------------------------------------

/// Value-typed group metadata owned by `World` with zero internal pointers.
/// Zero-sized when `Groups` has no fields.
///
/// All operations take `stores: *Stores` explicitly so `World` remains unpinned
/// and `SparseSet(T)` needs no runtime hook callbacks.
pub fn GroupState(comptime Stores: type, comptime Groups: type) type {
    const g_info = @typeInfo(Groups).@"struct";
    const num_groups = g_info.field_names.len;
    const num_owned = ownedStoreCount(Groups);
    const track_drift = builtin.mode.runtimeSafety() and num_groups > 0;

    if (num_groups == 0) {
        return struct {
            const Self = @This();

            pub fn groupSizePtr(self: *const Self, comptime _: usize) *const usize {
                _ = self;
                unreachable;
            }

            pub fn syncAll(self: *Self, stores: *Stores) void {
                _ = self;
                _ = stores;
            }

            pub fn resetAll(self: *Self, stores: *const Stores) void {
                _ = self;
                _ = stores;
            }

            pub fn hasGroupDrift(self: *const Self, stores: *const Stores, comptime _: usize) bool {
                _ = self;
                _ = stores;
                return false;
            }

            pub fn assertNoGroupDrift(self: *const Self, stores: *const Stores, comptime _: usize) void {
                _ = self;
                _ = stores;
            }
        };
    }

    return struct {
        const Self = @This();

        sizes: [num_groups]usize = @splat(0),
        /// Last known `structuralVersion()` of each owned store in runtime-safe builds.
        /// Used to catch accidental unmediated raw mutations to group-owned `SparseSet`s.
        versions: if (track_drift) [num_owned]usize else void = if (track_drift) @splat(0) else {},

        pub fn groupSizePtr(self: *const Self, comptime group_idx: usize) *const usize {
            return &self.sizes[group_idx];
        }

        /// O(1) incremental pack after inserting `entity_id` into owned `field_name`.
        pub fn packEntity(
            self: *Self,
            stores: *Stores,
            comptime group_idx: usize,
            comptime field_name: []const u8,
            entity_id: EntityIdType,
        ) void {
            const gname = g_info.field_names[group_idx];
            const owned = g_info.field_types[group_idx].owned_fields;
            const size = self.sizes[group_idx];

            const primary = &@field(stores.*, field_name);
            const idx = primary.indexOf(entity_id) orelse {
                self.recordGroupVersions(stores, group_idx);
                return;
            };
            if (idx < size) {
                log.trace(.group, "Group(.{s}).packEntity(.{s}): entity={d} already packed at slot={d} (size={d})", .{
                    gname,
                    field_name,
                    entity_id,
                    idx,
                    size,
                });
                self.recordGroupVersions(stores, group_idx);
                return; // already packed
            }

            // Incomplete membership -> leave outside prefix.
            inline for (owned) |fname| {
                if (comptime std.mem.eql(u8, fname, field_name)) continue;
                if (!@field(stores.*, fname).contains(entity_id)) {
                    log.trace(.group, "Group(.{s}).packEntity(.{s}): entity={d} incomplete (missing .{s})", .{
                        gname,
                        field_name,
                        entity_id,
                        fname,
                    });
                    self.recordGroupVersions(stores, group_idx);
                    return;
                }
            }

            // Pack: swap entity into dense slot `size` on every owned store.
            inline for (owned) |fname| {
                const store = &@field(stores.*, fname);
                const eidx = store.indexOf(entity_id).?;
                store.swapDense(eidx, size);
            }
            self.sizes[group_idx] = size + 1;
            self.recordGroupVersions(stores, group_idx);
            log.trace(.group, "Group(.{s}).packEntity(.{s}): packed entity={d} at slot={d} (new_size={d})", .{
                gname,
                field_name,
                entity_id,
                size,
                size + 1,
            });

            if (builtin.mode.runtimeSafety()) {
                self.debugAssertMember(stores, group_idx, entity_id);
            }
        }

        /// O(1) incremental unpack BEFORE removing `entity_id` from owned `field_name`.
        /// Caller must call `recordGroupVersions` after performing the removal.
        pub fn unpackEntity(
            self: *Self,
            stores: *Stores,
            comptime group_idx: usize,
            comptime field_name: []const u8,
            entity_id: EntityIdType,
        ) void {
            const gname = g_info.field_names[group_idx];
            const owned = g_info.field_types[group_idx].owned_fields;
            const size = self.sizes[group_idx];
            if (size == 0) return;

            const primary = &@field(stores.*, field_name);
            const idx = primary.indexOf(entity_id) orelse return;
            if (idx >= size) {
                log.trace(.group, "Group(.{s}).unpackEntity(.{s}): entity={d} outside prefix (idx={d} >= size={d})", .{
                    gname,
                    field_name,
                    entity_id,
                    idx,
                    size,
                });
                return; // not a member of the packed prefix
            }

            if (builtin.mode.runtimeSafety()) {
                self.debugAssertMember(stores, group_idx, entity_id);
            }

            const s = size - 1;
            // Unpack: swap with last packed slot on all owned stores.
            inline for (owned) |fname| {
                const store = &@field(stores.*, fname);
                const eidx = store.indexOf(entity_id).?;
                store.swapDense(eidx, s);
            }
            self.sizes[group_idx] = s;
            log.trace(.group, "Group(.{s}).unpackEntity(.{s}): unpacked entity={d} (slot={d}->{d}, new_size={d})", .{
                gname,
                field_name,
                entity_id,
                idx,
                s,
                s,
            });
        }

        /// Clear every owned store of `group_idx` retaining capacity and reset size to 0.
        pub fn clearGroup(self: *Self, stores: *Stores, comptime group_idx: usize) void {
            const owned = g_info.field_types[group_idx].owned_fields;
            inline for (owned) |fname| {
                @field(stores.*, fname).clearRetainingCapacity();
            }
            self.sizes[group_idx] = 0;
            self.recordGroupVersions(stores, group_idx);
        }

        /// Linear-time in-place partition reconciling `group_idx` after bulk raw store loads.
        pub fn syncGroup(self: *Self, stores: *Stores, comptime group_idx: usize) void {
            const gname = g_info.field_names[group_idx];
            const owned = g_info.field_types[group_idx].owned_fields;
            const prev_size = self.sizes[group_idx];

            // Choose the smallest owned store as the scan driver.
            var min_idx: usize = 0;
            var min_count: usize = @field(stores.*, owned[0]).count();
            inline for (owned[1..], 1..) |fname, i| {
                const c = @field(stores.*, fname).count();
                if (c < min_count) {
                    min_count = c;
                    min_idx = i;
                }
            }

            if (min_count == 0) {
                self.sizes[group_idx] = 0;
                self.recordGroupVersions(stores, group_idx);
                log.info(.group, "Group(.{s}).syncGroup: reconciled size={d}->0 (empty driver)", .{
                    gname,
                    prev_size,
                });
                return;
            }

            var write_idx: usize = 0;
            inline for (owned, 0..) |driver_name, di| {
                if (min_idx == di) {
                    const driver = &@field(stores.*, driver_name);
                    const n = driver.count();
                    var i: usize = 0;
                    while (i < n) : (i += 1) {
                        const eid = driver.entities()[i];
                        var in_all = true;
                        inline for (owned) |fname| {
                            if (comptime std.mem.eql(u8, fname, driver_name)) continue;
                            if (!@field(stores.*, fname).contains(eid)) {
                                in_all = false;
                                break;
                            }
                        }
                        if (in_all) {
                            inline for (owned) |fname| {
                                const store = &@field(stores.*, fname);
                                const eidx = store.indexOf(eid).?;
                                store.swapDense(eidx, write_idx);
                            }
                            write_idx += 1;
                        }
                    }
                    log.info(.group, "Group(.{s}).syncGroup: driver=.{s} ({d}), reconciled size={d}->{d}", .{
                        gname,
                        driver_name,
                        n,
                        prev_size,
                        write_idx,
                    });
                }
            }

            self.sizes[group_idx] = write_idx;
            self.recordGroupVersions(stores, group_idx);
        }

        /// Reconcile every declared `FullOwning` group in `Groups`.
        pub fn syncAll(self: *Self, stores: *Stores) void {
            inline for (0..num_groups) |gi| {
                self.syncGroup(stores, gi);
            }
        }

        /// Reset all group sizes to 0 and synchronize stored structural versions
        /// after all entity stores have been cleared (e.g. `World.clearEntities`).
        pub fn resetAll(self: *Self, stores: *const Stores) void {
            inline for (0..num_groups) |gi| {
                self.sizes[gi] = 0;
                self.recordGroupVersions(stores, gi);
            }
        }

        /// Snapshot current `structuralVersion()` of all owned stores in `group_idx`.
        pub fn recordGroupVersions(self: *Self, stores: *const Stores, comptime group_idx: usize) void {
            if (comptime !track_drift) return;
            const owned = g_info.field_types[group_idx].owned_fields;
            inline for (owned, 0..) |fname, fi| {
                const slot = comptime ownedStoreSlot(Groups, group_idx, fi);
                self.versions[slot] = @field(stores.*, fname).structuralVersion();
            }
        }

        /// Returns true in runtime-safe builds if any owned store of `group_idx` was
        /// structurally mutated outside `World` methods since the last pack/unpack/sync.
        pub fn hasGroupDrift(self: *const Self, stores: *const Stores, comptime group_idx: usize) bool {
            if (comptime !track_drift) return false;
            const owned = g_info.field_types[group_idx].owned_fields;
            inline for (owned, 0..) |fname, fi| {
                const slot = comptime ownedStoreSlot(Groups, group_idx, fi);
                if (@field(stores.*, fname).structuralVersion() != self.versions[slot]) {
                    return true;
                }
            }
            return false;
        }

        /// Panics in runtime-safe builds if any owned store of `group_idx` drifted.
        pub fn assertNoGroupDrift(self: *const Self, stores: *const Stores, comptime group_idx: usize) void {
            if (comptime !track_drift) return;
            const gname = g_info.field_names[group_idx];
            const owned = g_info.field_types[group_idx].owned_fields;
            inline for (owned, 0..) |fname, fi| {
                const slot = comptime ownedStoreSlot(Groups, group_idx, fi);
                const actual = @field(stores.*, fname).structuralVersion();
                const expected = self.versions[slot];
                if (actual != expected) {
                    log.warn(.group, "Group(.{s}).assertNoGroupDrift: store .{s} drifted (version {d} != {d})", .{
                        gname,
                        fname,
                        actual,
                        expected,
                    });
                    std.debug.panic(
                        "FullOwning group '{s}' store '{s}' was structurally mutated outside World (version {d} != {d}); use World.addComponent/removeComponent/clearGroup or call World.syncGroups()",
                        .{ gname, fname, actual, expected },
                    );
                }
            }
        }

        fn debugAssertMember(self: *const Self, stores: *const Stores, comptime group_idx: usize, entity_id: EntityIdType) void {
            const owned = g_info.field_types[group_idx].owned_fields;
            const size = self.sizes[group_idx];
            var first_idx: ?usize = null;
            inline for (owned) |fname| {
                const store = &@field(stores.*, fname);
                const eidx = store.indexOf(entity_id) orelse {
                    std.debug.panic("group member missing from store '{s}'", .{fname});
                };
                if (eidx >= size) {
                    std.debug.panic("group member index {d} >= size {d} on '{s}'", .{ eidx, size, fname });
                }
                if (first_idx) |fi| {
                    if (eidx != fi) {
                        std.debug.panic("group member index mismatch: {d} vs {d} on '{s}'", .{ fi, eidx, fname });
                    }
                } else {
                    first_idx = eidx;
                }
            }
            var i: usize = 0;
            while (i < size) : (i += 1) {
                const first_store = &@field(stores.*, owned[0]);
                const eid = first_store.entities()[i];
                inline for (owned) |fname| {
                    const store = &@field(stores.*, fname);
                    if (store.entities()[i] != eid) {
                        std.debug.panic("group prefix entity mismatch at {d} on '{s}'", .{ i, fname });
                    }
                }
            }
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const Singleton = @import("../store/singleton.zig").Singleton;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const Sprite = struct { id: u32 };
const ActiveTag = struct {};
const TestWallet = struct { gold: u32 = 0 };

const TestStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    sprite: SparseSet(Sprite),
    active: SparseSet(ActiveTag),
    wallet: Singleton(TestWallet),
};

test "FullOwning - extract owned_fields" {
    const M = FullOwning(.{ .pos, .vel });
    try testing.expectEqual(@as(usize, 2), M.owned_fields.len);
    try testing.expectEqualStrings("pos", M.owned_fields[0]);
    try testing.expectEqualStrings("vel", M.owned_fields[1]);
}

test "validateGroupsMessage - empty Groups ok" {
    const msg = comptime validateGroupsMessage(TestStores, struct {});
    try testing.expect(msg == null);
}

test "validateGroupsMessage - valid full-owning group" {
    const Groups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    const msg = comptime validateGroupsMessage(TestStores, Groups);
    try testing.expect(msg == null);
}

test "validateGroupsMessage - rejects singleton field in group" {
    const Groups = struct {
        bad: FullOwning(.{ .pos, .wallet }),
    };
    const msg = comptime validateGroupsMessage(TestStores, Groups);
    try testing.expect(msg != null);
}

test "validateGroupsMessage - double-own rejected" {
    const Groups = struct {
        movers: FullOwning(.{ .pos, .vel }),
        renderables: FullOwning(.{ .pos, .sprite }),
    };
    const msg = comptime validateGroupsMessage(TestStores, Groups);
    try testing.expect(msg != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "double-own") != null);
}

test "validateGroupsMessage - single-field group rejected by FullOwning" {
    const OneField = struct {
        pub const owned_fields: []const []const u8 = &.{"pos"};
        pub const is_full_owning_group = true;
    };
    const Groups = struct {
        bad: OneField,
    };
    const msg = comptime validateGroupsMessage(TestStores, Groups);
    try testing.expect(msg != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "at least 2") != null);
}

test "validateGroupsMessage - unknown field rejected" {
    const Groups = struct {
        movers: FullOwning(.{ .pos, .nope }),
    };
    const msg = comptime validateGroupsMessage(TestStores, Groups);
    try testing.expect(msg != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "unknown") != null);
}

test "ownedFieldsCollideWithEntities - rejects entities store name" {
    try testing.expect(ownedFieldsCollideWithEntities(&.{ "pos", "entities" }));
    try testing.expect(!ownedFieldsCollideWithEntities(&.{ "pos", "vel" }));
}

test "findGroupIndexByName and findGroupForField" {
    const Groups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    try testing.expectEqual(@as(?usize, 0), comptime findGroupIndexByName(Groups, "movers"));
    try testing.expectEqual(@as(?usize, null), comptime findGroupIndexByName(Groups, "renderables"));
    try testing.expectEqual(@as(?usize, 0), comptime findGroupForField(Groups, "pos"));
    try testing.expectEqual(@as(?usize, 0), comptime findGroupForField(Groups, "vel"));
    try testing.expectEqual(@as(?usize, null), comptime findGroupForField(Groups, "sprite"));
}

test "GroupState - empty Groups is zero-sized" {
    try testing.expectEqual(@as(usize, 0), @sizeOf(GroupState(TestStores, struct {})));
}

test "GroupState - packEntity, unpackEntity, clearGroup, and ZST FullOwningGroup" {
    const Groups = struct {
        active_pos: FullOwning(.{ .pos, .active }),
    };
    var stores: TestStores = .{
        .pos = .empty,
        .vel = .empty,
        .sprite = .empty,
        .active = .empty,
        .wallet = Singleton(TestWallet).init(testing.allocator),
    };
    defer {
        stores.pos.deinit(testing.allocator);
        stores.vel.deinit(testing.allocator);
        stores.sprite.deinit(testing.allocator);
        stores.active.deinit(testing.allocator);
        stores.wallet.deinit(testing.allocator);
    }

    var state: GroupState(TestStores, Groups) = .{};
    const View = FullOwningGroup(TestStores, Groups, .active_pos);

    try stores.pos.insert(testing.allocator, 1, .{ .x = 1, .y = 2 });
    state.packEntity(&stores, 0, "pos", 1);
    try testing.expectEqual(@as(usize, 0), state.sizes[0]);
    try testing.expect(!state.hasGroupDrift(&stores, 0));

    try stores.active.insert(testing.allocator, 1, .{});
    state.packEntity(&stores, 0, "active", 1);
    try testing.expect(!state.hasGroupDrift(&stores, 0));

    const view: View = .{ .stores = &stores, .size_ptr = state.groupSizePtr(0) };
    const g = view.groupSlice();
    try testing.expectEqual([]const EntityIdType, @TypeOf(g.entities));
    try testing.expectEqual(@as(usize, 1), view.size());
    try testing.expectEqual(@as(usize, 1), g.pos.len);
    try testing.expectEqual(@as(usize, 1), g.active.len);
    try testing.expectEqual(@as(usize, 1), g.entities.len);
    try testing.expectEqual(@as(f32, 1), g.pos[0].x);

    view.groupSlice().pos[0].x = 99;
    try testing.expectEqual(@as(f32, 99), stores.pos.get(1).?.x);

    // Unpack + remove
    state.unpackEntity(&stores, 0, "active", 1);
    _ = stores.active.remove(1);
    state.recordGroupVersions(&stores, 0);
    try testing.expectEqual(@as(usize, 0), view.size());
    try testing.expect(!state.hasGroupDrift(&stores, 0));

    // Clear group
    try stores.active.insert(testing.allocator, 1, .{});
    state.packEntity(&stores, 0, "active", 1);
    try testing.expectEqual(@as(usize, 1), view.size());
    state.clearGroup(&stores, 0);
    try testing.expectEqual(@as(usize, 0), view.size());
    try testing.expectEqual(@as(usize, 0), stores.pos.count());
    try testing.expectEqual(@as(usize, 0), stores.active.count());
    try testing.expect(!state.hasGroupDrift(&stores, 0));
}

test "GroupState - drift detection catches unmediated raw insert and syncGroup reconciles" {
    const Groups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    var stores: TestStores = .{
        .pos = .empty,
        .vel = .empty,
        .sprite = .empty,
        .active = .empty,
        .wallet = Singleton(TestWallet).init(testing.allocator),
    };
    defer {
        stores.pos.deinit(testing.allocator);
        stores.vel.deinit(testing.allocator);
        stores.sprite.deinit(testing.allocator);
        stores.active.deinit(testing.allocator);
        stores.wallet.deinit(testing.allocator);
    }

    var state: GroupState(TestStores, Groups) = .{};

    // Raw bulk inserts bypassing GroupState
    try stores.pos.insert(testing.allocator, 10, .{ .x = 10, .y = 0 });
    try stores.pos.insert(testing.allocator, 20, .{ .x = 20, .y = 0 });
    try stores.pos.insert(testing.allocator, 30, .{ .x = 30, .y = 0 });
    try stores.vel.insert(testing.allocator, 30, .{ .dx = 3, .dy = 0 });
    try stores.vel.insert(testing.allocator, 10, .{ .dx = 1, .dy = 0 });
    try stores.vel.insert(testing.allocator, 40, .{ .dx = 4, .dy = 0 });

    if (builtin.mode.runtimeSafety()) {
        try testing.expect(state.hasGroupDrift(&stores, 0));
    } else {
        try testing.expect(!state.hasGroupDrift(&stores, 0));
    }

    state.syncAll(&stores);
    try testing.expect(!state.hasGroupDrift(&stores, 0));
    try testing.expectEqual(@as(usize, 2), state.sizes[0]);

    // Prefix [0..2) must contain exactly {10, 30} aligned across both stores
    for (0..2) |i| {
        const eid = stores.pos.entities()[i];
        try testing.expectEqual(eid, stores.vel.entities()[i]);
        try testing.expect(eid == 10 or eid == 30);
    }
}
