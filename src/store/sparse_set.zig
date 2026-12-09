const std = @import("std");
const builtin = @import("builtin");
const EntityIdType = @import("../entity/constants.zig").EntityIdType;
pub const StoreKind = @import("store_kind.zig").StoreKind;
const log = @import("../log.zig");

/// Unmanaged paged sparse set mapping dense, recycled `EntityIdType` keys to
/// tightly packed Structure-of-Arrays dense storage.
///
/// - Sparse index: lazily allocated fixed-size pages (`PAGE_SIZE` entries) for
///   O(1) non-hashing lookup without allocating `O(max_entity_id)` for rare components.
/// - Dense storage: parallel `entity_ids` and `values` arrays (`values` occupies
///   zero heap bytes when `@sizeOf(T) == 0`).
/// - Unmanaged: zero-initialized with `.empty`; pass `allocator` only to
///   allocating/freeing operations (`insert`, `ensureTotalCapacity`, `clearAndFree`, `deinit`).
pub fn SparseSet(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const store_kind: StoreKind = .entity_store;
        pub const Elem = T;

        pub const PAGE_SHIFT: std.math.Log2Int(EntityIdType) = 10;
        pub const PAGE_SIZE: usize = @as(usize, 1) << PAGE_SHIFT;
        pub const PAGE_MASK: EntityIdType = @intCast(PAGE_SIZE - 1);
        pub const Page = [PAGE_SIZE]EntityIdType;
        pub const EMPTY: EntityIdType = std.math.maxInt(EntityIdType);

        const is_zst = @sizeOf(T) == 0;
        const track_mutations = builtin.mode.runtimeSafety();

        var zst_dummy: T = undefined;

        pages: std.ArrayList(?*Page),
        entity_ids: std.ArrayList(EntityIdType),
        values_storage: if (is_zst) void else std.ArrayList(T),
        /// Incremented on committed structural changes in runtime-safe builds.
        /// Zero-sized in ReleaseFast / ReleaseSmall.
        structural_version: if (track_mutations) usize else void,

        pub const empty: Self = .{
            .pages = .empty,
            .entity_ids = .empty,
            .values_storage = if (is_zst) {} else .empty,
            .structural_version = if (track_mutations) 0 else {},
        };

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.pages.items) |maybe_page| {
                if (maybe_page) |page| allocator.destroy(page);
            }
            self.pages.deinit(allocator);
            self.entity_ids.deinit(allocator);
            if (!is_zst) self.values_storage.deinit(allocator);
        }

        pub fn ensureTotalCapacity(self: *Self, allocator: std.mem.Allocator, cap: usize) !void {
            try self.entity_ids.ensureTotalCapacity(allocator, cap);
            if (!is_zst) try self.values_storage.ensureTotalCapacity(allocator, cap);
        }

        pub fn capacity(self: *const Self) usize {
            return self.entity_ids.capacity;
        }

        pub fn count(self: *const Self) usize {
            return self.entity_ids.items.len;
        }

        pub fn structuralVersion(self: *const Self) usize {
            if (track_mutations) return self.structural_version;
            return 0;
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

        pub fn valuesMut(self: *Self) []T {
            if (is_zst) {
                const ptr: [*]T = @ptrCast(&zst_dummy);
                return ptr[0..self.entity_ids.items.len];
            }
            return self.values_storage.items;
        }

        /// Dense index of `entity_id`, or null if absent.
        pub fn indexOf(self: *const Self, entity_id: EntityIdType) ?usize {
            if (entity_id == EMPTY) return null;
            const page_idx: usize = @intCast(entity_id >> PAGE_SHIFT);
            if (page_idx >= self.pages.items.len) return null;
            const page = self.pages.items[page_idx] orelse return null;
            const offset: usize = @intCast(entity_id & PAGE_MASK);
            const dense = page[offset];
            if (dense == EMPTY) return null;
            return @intCast(dense);
        }

        pub fn contains(self: *const Self, entity_id: EntityIdType) bool {
            return self.indexOf(entity_id) != null;
        }

        pub fn get(self: *const Self, entity_id: EntityIdType) ?*const T {
            const idx = self.indexOf(entity_id) orelse return null;
            if (is_zst) return &zst_dummy;
            return &self.values_storage.items[idx];
        }

        pub fn getMut(self: *Self, entity_id: EntityIdType) ?*T {
            const idx = self.indexOf(entity_id) orelse return null;
            if (is_zst) return &zst_dummy;
            return &self.values_storage.items[idx];
        }

        /// Insert a component for `entity_id`, or overwrite its value in place if
        /// already present. Value-only updates never allocate, invalidate pointers,
        /// or bump `structural_version`.
        ///
        /// Strong OOM safety: on allocation failure, the store is left completely unchanged.
        pub fn insert(
            self: *Self,
            allocator: std.mem.Allocator,
            entity_id: EntityIdType,
            value: T,
        ) error{ OutOfMemory, InvalidEntityId }!void {
            if (entity_id == EMPTY) {
                log.warn(.store, "SparseSet({s}).insert: rejected reserved EMPTY entity id", .{@typeName(T)});
                return error.InvalidEntityId;
            }

            const page_idx: usize = @intCast(entity_id >> PAGE_SHIFT);
            const offset: usize = @intCast(entity_id & PAGE_MASK);

            // Fast path: value-only update on existing entity.
            if (page_idx < self.pages.items.len) {
                if (self.pages.items[page_idx]) |page| {
                    const existing = page[offset];
                    if (existing != EMPTY) {
                        if (!is_zst) self.values_storage.items[@intCast(existing)] = value;
                        log.trace(.store, "SparseSet({s}).insert: overwrite entity={d} dense_idx={d}", .{
                            @typeName(T),
                            entity_id,
                            existing,
                        });
                        return;
                    }
                }
            }

            // Guard against dense index colliding with the EMPTY sentinel.
            if (self.entity_ids.items.len >= EMPTY) return error.OutOfMemory;

            // Reserve phase: all fallible allocations before any logical mutation.
            try self.entity_ids.ensureUnusedCapacity(allocator, 1);
            if (!is_zst) try self.values_storage.ensureUnusedCapacity(allocator, 1);

            const need_dir_grow = page_idx >= self.pages.items.len;
            if (need_dir_grow) {
                try self.pages.ensureTotalCapacity(allocator, page_idx + 1);
            }

            const need_page = need_dir_grow or (self.pages.items[page_idx] == null);
            var new_page: ?*Page = null;
            if (need_page) {
                const p = try allocator.create(Page);
                @memset(p, EMPTY);
                new_page = p;
            }

            // Commit phase: infallible.
            if (need_dir_grow) {
                const old_len = self.pages.items.len;
                self.pages.items.len = page_idx + 1;
                @memset(self.pages.items[old_len .. page_idx + 1], null);
            }
            if (new_page) |p| {
                self.pages.items[page_idx] = p;
                log.trace(.store, "SparseSet({s}).insert: allocated sparse page {d} (dir_len={d})", .{
                    @typeName(T),
                    page_idx,
                    self.pages.items.len,
                });
            }

            const dense_idx: EntityIdType = @intCast(self.entity_ids.items.len);
            self.entity_ids.appendAssumeCapacity(entity_id);
            if (!is_zst) self.values_storage.appendAssumeCapacity(value);
            self.pages.items[page_idx].?[offset] = dense_idx;
            self.bumpVersion();
            log.trace(.store, "SparseSet({s}).insert: added entity={d} dense_idx={d} (count={d})", .{
                @typeName(T),
                entity_id,
                dense_idx,
                self.entity_ids.items.len,
            });
        }

        /// O(1) swap-remove. Does not allocate. Returns true if removed, false if absent.
        pub fn remove(self: *Self, entity_id: EntityIdType) bool {
            const idx = self.indexOf(entity_id) orelse return false;
            self.sparseSlotPtr(entity_id).* = EMPTY;

            const last = self.entity_ids.items.len - 1;
            var swapped_eid: ?EntityIdType = null;
            if (idx != last) {
                const last_eid = self.entity_ids.items[last];
                self.entity_ids.items[idx] = last_eid;
                if (!is_zst) self.values_storage.items[idx] = self.values_storage.items[last];
                self.sparseSlotPtr(last_eid).* = @intCast(idx);
                swapped_eid = last_eid;
            }
            _ = self.entity_ids.pop();
            if (!is_zst) _ = self.values_storage.pop();
            self.bumpVersion();
            if (swapped_eid) |tail_eid| {
                log.trace(.store, "SparseSet({s}).remove: entity={d} idx={d} swapped_tail={d} (count={d})", .{
                    @typeName(T),
                    entity_id,
                    idx,
                    tail_eid,
                    self.entity_ids.items.len,
                });
            } else {
                log.trace(.store, "SparseSet({s}).remove: entity={d} idx={d} (tail pop, count={d})", .{
                    @typeName(T),
                    entity_id,
                    idx,
                    self.entity_ids.items.len,
                });
            }
            return true;
        }

        /// Pure dense-slot permute: swaps `entity_ids`, `values`, and sparse indices.
        pub fn swapDense(self: *Self, i: usize, j: usize) void {
            if (i == j) return;
            std.debug.assert(i < self.entity_ids.items.len);
            std.debug.assert(j < self.entity_ids.items.len);

            const eid_i = self.entity_ids.items[i];
            const eid_j = self.entity_ids.items[j];

            self.entity_ids.items[i] = eid_j;
            self.entity_ids.items[j] = eid_i;

            if (!is_zst) {
                const tmp = self.values_storage.items[i];
                self.values_storage.items[i] = self.values_storage.items[j];
                self.values_storage.items[j] = tmp;
            }

            self.sparseSlotPtr(eid_i).* = @intCast(j);
            self.sparseSlotPtr(eid_j).* = @intCast(i);
            self.bumpVersion();
            log.trace(.store, "SparseSet({s}).swapDense: [{d}](e={d}) <-> [{d}](e={d})", .{
                @typeName(T),
                i,
                eid_i,
                j,
                eid_j,
            });
        }

        /// Pre-allocate dense storage and any missing sparse pages required to
        /// replace this store's contents with `src_entities`.
        ///
        /// Strong logical OOM safety: on allocation failure, newly allocated
        /// empty sparse pages (filled with `EMPTY`) remain owned by `self.pages`
        /// for leak-free cleanup while logical membership, dense slices, and
        /// `structuralVersion()` stay completely unchanged.
        pub fn reserveForDenseEntities(
            self: *Self,
            allocator: std.mem.Allocator,
            src_entities: []const EntityIdType,
        ) std.mem.Allocator.Error!void {
            try self.entity_ids.ensureTotalCapacity(allocator, src_entities.len);
            if (!is_zst) try self.values_storage.ensureTotalCapacity(allocator, src_entities.len);
            if (src_entities.len == 0) return;

            var max_page_idx: usize = 0;
            for (src_entities) |eid| {
                std.debug.assert(eid != EMPTY);
                const page_idx: usize = @intCast(eid >> PAGE_SHIFT);
                if (page_idx > max_page_idx) max_page_idx = page_idx;
            }

            if (max_page_idx >= self.pages.items.len) {
                try self.pages.ensureTotalCapacity(allocator, max_page_idx + 1);
                const old_len = self.pages.items.len;
                self.pages.items.len = max_page_idx + 1;
                @memset(self.pages.items[old_len .. max_page_idx + 1], null);
            }

            for (src_entities) |eid| {
                const page_idx: usize = @intCast(eid >> PAGE_SHIFT);
                if (self.pages.items[page_idx] == null) {
                    const page = try allocator.create(Page);
                    @memset(page, EMPTY);
                    self.pages.items[page_idx] = page;
                    log.trace(.store, "SparseSet({s}).reserveForDenseEntities: allocated sparse page {d} (dir_len={d})", .{
                        @typeName(T),
                        page_idx,
                        self.pages.items.len,
                    });
                }
            }
        }

        /// Infallible dense replacement assuming `reserveForDenseEntities` has
        /// already succeeded for `src_entities` (which must contain unique,
        /// non-`EMPTY` entity IDs). Preserves exact dense ordering and bumps
        /// `structural_version`.
        pub fn commitDenseReplaceAssumeCapacity(
            self: *Self,
            src_entities: []const EntityIdType,
            src_values: []const T,
        ) void {
            std.debug.assert(src_entities.len == src_values.len);
            std.debug.assert(self.entity_ids.capacity >= src_entities.len);
            if (!is_zst) std.debug.assert(self.values_storage.capacity >= src_values.len);

            const prev_count = self.entity_ids.items.len;
            for (self.entity_ids.items) |eid| {
                self.sparseSlotPtr(eid).* = EMPTY;
            }

            self.entity_ids.items.len = src_entities.len;
            if (src_entities.len > 0) {
                @memcpy(self.entity_ids.items, src_entities);
                if (!is_zst) {
                    self.values_storage.items.len = src_values.len;
                    @memcpy(self.values_storage.items, src_values);
                }
                for (src_entities, 0..) |eid, dense_idx| {
                    self.sparseSlotPtr(eid).* = @intCast(dense_idx);
                }
            } else {
                if (!is_zst) self.values_storage.items.len = 0;
            }
            self.bumpVersion();
            log.trace(.store, "SparseSet({s}).commitDenseReplace: count {d}->{d}", .{
                @typeName(T),
                prev_count,
                src_entities.len,
            });
        }

        /// Replace this store's contents with an exact copy of `src`, preserving
        /// exact dense ordering (`entities()` and `values()`) and retaining dense
        /// capacity and warm sparse pages for zero-allocation steady-state reuse.
        ///
        /// Self-copy (`self == src`) is a no-op that does not bump `structural_version`.
        /// Strong OOM safety: on allocation failure, logical state and
        /// `structuralVersion()` remain completely unchanged.
        pub fn copyFrom(
            self: *Self,
            allocator: std.mem.Allocator,
            src: *const Self,
        ) std.mem.Allocator.Error!void {
            if (self == src) return;
            try self.reserveForDenseEntities(allocator, src.entities());
            self.commitDenseReplaceAssumeCapacity(src.entities(), src.values());
        }

        /// Bulk clear in O(count) time, retaining dense capacity and allocated sparse pages.
        pub fn clearRetainingCapacity(self: *Self) void {
            const prev_count = self.entity_ids.items.len;
            for (self.entity_ids.items) |eid| {
                self.sparseSlotPtr(eid).* = EMPTY;
            }
            self.entity_ids.clearRetainingCapacity();
            if (!is_zst) self.values_storage.clearRetainingCapacity();
            self.bumpVersion();
            if (prev_count > 0) {
                log.trace(.store, "SparseSet({s}).clearRetainingCapacity: cleared={d} (retained_cap={d})", .{
                    @typeName(T),
                    prev_count,
                    self.entity_ids.capacity,
                });
            }
        }

        /// Release all sparse and dense heap memory, resetting the store to empty.
        pub fn clearAndFree(self: *Self, allocator: std.mem.Allocator) void {
            const prev_count = self.entity_ids.items.len;
            const prev_pages = self.pages.items.len;
            for (self.pages.items) |maybe_page| {
                if (maybe_page) |page| allocator.destroy(page);
            }
            self.pages.clearAndFree(allocator);
            self.entity_ids.clearAndFree(allocator);
            if (!is_zst) self.values_storage.clearAndFree(allocator);
            self.bumpVersion();
            log.trace(.store, "SparseSet({s}).clearAndFree: cleared={d}, freed_dir_pages={d}", .{
                @typeName(T),
                prev_count,
                prev_pages,
            });
        }

        inline fn sparseSlotPtr(self: *Self, entity_id: EntityIdType) *EntityIdType {
            const page_idx: usize = @intCast(entity_id >> PAGE_SHIFT);
            const offset: usize = @intCast(entity_id & PAGE_MASK);
            return &self.pages.items[page_idx].?[offset];
        }

        inline fn bumpVersion(self: *Self) void {
            if (track_mutations) {
                self.structural_version +%= 1;
            }
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const TestValue = i32;

const FailingAllocator = struct {
    fail_after: usize,
    alloc_count: usize = 0,
    inner: std.mem.Allocator,

    fn allocator(self: *FailingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailingAllocator = @ptrCast(@alignCast(ctx));
        if (self.alloc_count >= self.fail_after) return null;
        self.alloc_count += 1;
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FailingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and self.alloc_count >= self.fail_after) return false;
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *FailingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and self.alloc_count >= self.fail_after) return null;
        self.alloc_count += 1;
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailingAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

test "SparseSet - empty store requires zero allocations" {
    var fail_alloc: FailingAllocator = .{ .fail_after = 0, .inner = testing.allocator };
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(fail_alloc.allocator());

    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expect(!set.contains(0));
    try testing.expect(set.get(0) == null);
    try testing.expect(set.getMut(0) == null);
    try testing.expect(set.indexOf(0) == null);
    try testing.expectEqual(@as(usize, 0), set.entities().len);
    try testing.expectEqual(@as(usize, 0), set.values().len);
    try testing.expectEqual(@as(usize, 0), fail_alloc.alloc_count);
}

test "SparseSet - basic insert, contains, get, getMut, count" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    try set.insert(testing.allocator, 5, 100);
    try set.insert(testing.allocator, 10, 200);

    try testing.expect(set.contains(5));
    try testing.expect(set.contains(10));
    try testing.expect(!set.contains(999));
    try testing.expect(!set.contains(5000)); // unallocated page
    try testing.expectEqual(@as(usize, 2), set.count());

    try testing.expectEqual(@as(TestValue, 100), set.get(5).?.*);
    set.getMut(5).?.* = 150;
    try testing.expectEqual(@as(TestValue, 150), set.get(5).?.*);

    // Const receiver works for read-only access
    const const_set: *const SparseSet(TestValue) = &set;
    try testing.expectEqual(@as(TestValue, 200), const_set.get(10).?.*);
}

test "SparseSet - paged sparse allocates only touched pages" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    // Insert into page 3 (entity ID >= 3 * PAGE_SIZE). Pages 0, 1, 2 must remain null.
    const eid: EntityIdType = @intCast(3 * SparseSet(TestValue).PAGE_SIZE + 7);
    try set.insert(testing.allocator, eid, 42);

    try testing.expectEqual(@as(usize, 4), set.pages.items.len);
    try testing.expect(set.pages.items[0] == null);
    try testing.expect(set.pages.items[1] == null);
    try testing.expect(set.pages.items[2] == null);
    try testing.expect(set.pages.items[3] != null);

    try testing.expect(!set.contains(0));
    try testing.expect(!set.contains(@intCast(2 * SparseSet(TestValue).PAGE_SIZE)));
    try testing.expectEqual(@as(TestValue, 42), set.get(eid).?.*);
}

test "SparseSet - value-only update does not allocate, invalidate pointers, or bump version" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    try set.insert(testing.allocator, 42, 123);
    const ptr = set.get(42).?;
    const version_before = set.structuralVersion();

    var no_alloc: FailingAllocator = .{ .fail_after = 0, .inner = testing.allocator };
    try set.insert(no_alloc.allocator(), 42, 999);

    try testing.expectEqual(@as(usize, 0), no_alloc.alloc_count);
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expectEqual(version_before, set.structuralVersion());
    try testing.expectEqual(@as(TestValue, 999), ptr.*);
}

test "SparseSet - OOM atomicity across every allocation failure point" {
    // Test failing on the 0th, 1st, 2nd, 3rd allocation during insert into a new page.
    for (0..4) |fail_after| {
        var set: SparseSet(TestValue) = .empty;
        defer set.deinit(testing.allocator);

        try set.insert(testing.allocator, 1, 10);
        const version_before = set.structuralVersion();
        const count_before = set.count();

        var fail_alloc: FailingAllocator = .{ .fail_after = fail_after, .inner = testing.allocator };
        const far_id: EntityIdType = @intCast(5 * SparseSet(TestValue).PAGE_SIZE + 3);
        const result = set.insert(fail_alloc.allocator(), far_id, 50);

        if (result) |_| {
            // Succeeded once fail_after exceeded required allocations.
            try testing.expect(set.contains(far_id));
            try testing.expectEqual(@as(TestValue, 50), set.get(far_id).?.*);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(!set.contains(far_id));
            try testing.expectEqual(count_before, set.count());
            try testing.expectEqual(version_before, set.structuralVersion());
            try testing.expectEqual(@as(TestValue, 10), set.get(1).?.*);
        }
    }
}

test "SparseSet - rejects reserved invalid sentinel entity ID" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    const invalid_id = std.math.maxInt(EntityIdType);
    try testing.expectError(error.InvalidEntityId, set.insert(testing.allocator, invalid_id, 1));
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expect(!set.contains(invalid_id));
    try testing.expect(set.get(invalid_id) == null);
}

test "SparseSet - remove with swap-remove and absent no-op" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    try set.insert(testing.allocator, 1, 10);
    try set.insert(testing.allocator, 2, 20);
    try set.insert(testing.allocator, 3, 30);

    try testing.expect(!set.remove(999));
    try testing.expect(set.remove(2));
    try testing.expect(!set.remove(2));

    try testing.expect(!set.contains(2));
    try testing.expectEqual(@as(usize, 2), set.count());
    try testing.expectEqual(@as(TestValue, 10), set.get(1).?.*);
    try testing.expectEqual(@as(TestValue, 30), set.get(3).?.*);
    try testing.expectEqual(@as(usize, 1), set.indexOf(3).?);
}

test "SparseSet - dense slices are parallel and entities() is immutable" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    try set.insert(testing.allocator, 10, 100);
    try set.insert(testing.allocator, 20, 200);
    try set.insert(testing.allocator, 5, 50);

    try testing.expectEqual([]const EntityIdType, @TypeOf(set.entities()));
    try testing.expectEqual([]const TestValue, @TypeOf(set.values()));
    try testing.expectEqual([]TestValue, @TypeOf(set.valuesMut()));

    for (set.valuesMut()) |*v| v.* *= 2;
    for (set.entities(), set.values()) |eid, val| {
        try testing.expectEqual(val, set.get(eid).?.*);
    }
    try testing.expectEqual(@as(TestValue, 200), set.get(10).?.*);
    try testing.expectEqual(@as(TestValue, 400), set.get(20).?.*);
    try testing.expectEqual(@as(TestValue, 100), set.get(5).?.*);
}

test "SparseSet - zero-sized tag component allocates zero payload bytes" {
    const Poisoned = struct {};
    try testing.expectEqual(@as(usize, 0), @sizeOf(Poisoned));

    var set: SparseSet(Poisoned) = .empty;
    defer set.deinit(testing.allocator);

    try testing.expectEqual(void, @TypeOf(set.values_storage));

    try set.insert(testing.allocator, 2, .{});
    try set.insert(testing.allocator, 7, .{});
    try set.insert(testing.allocator, 1500, .{});

    try testing.expectEqual(@as(usize, 3), set.count());
    try testing.expect(set.contains(2));
    try testing.expect(set.contains(7));
    try testing.expect(set.contains(1500));
    try testing.expect(set.get(7) != null);
    try testing.expect(set.getMut(7) != null);
    try testing.expect(set.get(99) == null);
    try testing.expectEqual(@as(usize, 3), set.entities().len);
    try testing.expectEqual(@as(usize, 3), set.values().len);
    try testing.expectEqual(@as(usize, 3), set.valuesMut().len);

    set.swapDense(0, 2);
    try testing.expectEqual(@as(EntityIdType, 1500), set.entities()[0]);
    try testing.expectEqual(@as(usize, 0), set.indexOf(1500).?);

    try testing.expect(set.remove(7));
    try testing.expect(!set.contains(7));
    try testing.expectEqual(@as(usize, 2), set.count());

    set.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expect(!set.contains(2));
    try testing.expect(!set.contains(1500));
}

test "SparseSet - clearRetainingCapacity and clearAndFree" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    try set.ensureTotalCapacity(testing.allocator, 16);
    try set.insert(testing.allocator, 1, 10);
    try set.insert(testing.allocator, 2048, 20);

    const cap_before = set.capacity();
    try testing.expect(cap_before >= 16);

    set.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expect(!set.contains(1));
    try testing.expect(!set.contains(2048));
    try testing.expectEqual(cap_before, set.capacity());

    // Re-insert into already warm page and dense buffers
    try set.insert(testing.allocator, 1, 99);
    try testing.expectEqual(@as(TestValue, 99), set.get(1).?.*);

    set.clearAndFree(testing.allocator);
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expectEqual(@as(usize, 0), set.capacity());
    try testing.expectEqual(@as(usize, 0), set.pages.items.len);
    try testing.expect(!set.contains(1));

    // Reusable after clearAndFree
    try set.insert(testing.allocator, 3, 30);
    try testing.expectEqual(@as(TestValue, 30), set.get(3).?.*);
}

test "SparseSet - swapDense permutes entity_ids, values, and sparse pages" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    try set.insert(testing.allocator, 10, 100);
    try set.insert(testing.allocator, 20, 200);
    try set.insert(testing.allocator, 3000, 300);

    set.swapDense(0, 2);

    try testing.expectEqual(@as(EntityIdType, 3000), set.entities()[0]);
    try testing.expectEqual(@as(EntityIdType, 20), set.entities()[1]);
    try testing.expectEqual(@as(EntityIdType, 10), set.entities()[2]);
    try testing.expectEqual(@as(TestValue, 300), set.values()[0]);
    try testing.expectEqual(@as(TestValue, 200), set.values()[1]);
    try testing.expectEqual(@as(TestValue, 100), set.values()[2]);
    try testing.expectEqual(@as(usize, 2), set.indexOf(10).?);
    try testing.expectEqual(@as(usize, 1), set.indexOf(20).?);
    try testing.expectEqual(@as(usize, 0), set.indexOf(3000).?);
    try testing.expectEqual(@as(TestValue, 100), set.get(10).?.*);
    try testing.expectEqual(@as(TestValue, 300), set.get(3000).?.*);

    // No-op when i == j
    set.swapDense(1, 1);
    try testing.expectEqual(@as(EntityIdType, 20), set.entities()[1]);
}

test "SparseSet - hook-free layout omits group_hook and clearRetainingCapacityUnchecked" {
    const S = SparseSet(TestValue);
    try testing.expect(!@hasField(S, "group_hook"));
    try testing.expect(!@hasDecl(S, "clearRetainingCapacityUnchecked"));

    const expected_size: usize = @sizeOf(std.ArrayList(?*S.Page)) +
        @sizeOf(std.ArrayList(EntityIdType)) +
        @sizeOf(std.ArrayList(TestValue)) +
        (if (comptime builtin.mode.runtimeSafety()) @sizeOf(usize) else 0);
    try testing.expectEqual(expected_size, @sizeOf(S));
}

test "SparseSet - structural_version is zero-sized when runtime safety is off" {
    const S = SparseSet(TestValue);
    if (builtin.mode.runtimeSafety()) {
        try testing.expectEqual(usize, @FieldType(S, "structural_version"));
    } else {
        try testing.expectEqual(void, @FieldType(S, "structural_version"));
        try testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(S, "structural_version")));
    }
}

test "SparseSet - many insert/remove cycles across pages" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);

    var i: EntityIdType = 0;
    while (i < 2500) : (i += 1) {
        try set.insert(testing.allocator, i, @intCast(i * 3));
    }
    try testing.expectEqual(@as(usize, 2500), set.count());

    i = 0;
    while (i < 2500) : (i += 2) {
        try testing.expect(set.remove(i));
    }
    try testing.expectEqual(@as(usize, 1250), set.count());

    i = 1;
    while (i < 2500) : (i += 2) {
        try testing.expect(set.contains(i));
        try testing.expectEqual(@as(TestValue, @intCast(i * 3)), set.get(i).?.*);
    }
    i = 0;
    while (i < 2500) : (i += 2) {
        try testing.expect(!set.contains(i));
    }
}

test "SparseSet - copyFrom preserves exact dense order across pages and drops stale entries" {
    var src: SparseSet(TestValue) = .empty;
    defer src.deinit(testing.allocator);
    var dst: SparseSet(TestValue) = .empty;
    defer dst.deinit(testing.allocator);

    const p0: EntityIdType = 7;
    const p2: EntityIdType = @intCast(2 * SparseSet(TestValue).PAGE_SIZE + 13);
    const p4: EntityIdType = @intCast(4 * SparseSet(TestValue).PAGE_SIZE + 5);
    try src.insert(testing.allocator, p0, 100);
    try src.insert(testing.allocator, p2, 200);
    try src.insert(testing.allocator, p4, 400);
    // Permute dense order to ensure copyFrom preserves exact order, not insertion order.
    src.swapDense(0, 2);

    // Pre-populate dst with unrelated entries including on another page.
    const old_id: EntityIdType = @intCast(1 * SparseSet(TestValue).PAGE_SIZE + 9);
    try dst.insert(testing.allocator, old_id, -1);
    try dst.insert(testing.allocator, p0, -2);

    const version_before = dst.structuralVersion();
    try dst.copyFrom(testing.allocator, &src);

    try testing.expectEqualSlices(EntityIdType, src.entities(), dst.entities());
    try testing.expectEqualSlices(TestValue, src.values(), dst.values());
    try testing.expect(!dst.contains(old_id));
    for (src.entities(), 0..) |eid, idx| {
        try testing.expectEqual(@as(?usize, idx), dst.indexOf(eid));
        try testing.expectEqual(src.get(eid).?.*, dst.get(eid).?.*);
    }
    if (builtin.mode.runtimeSafety()) {
        try testing.expect(dst.structuralVersion() != version_before);
    }
}

test "SparseSet - copyFrom reuses warm capacity and sparse pages with zero allocations" {
    var src_a: SparseSet(TestValue) = .empty;
    defer src_a.deinit(testing.allocator);
    var src_b: SparseSet(TestValue) = .empty;
    defer src_b.deinit(testing.allocator);
    var dst: SparseSet(TestValue) = .empty;
    defer dst.deinit(testing.allocator);

    const p0: EntityIdType = 3;
    const p3: EntityIdType = @intCast(3 * SparseSet(TestValue).PAGE_SIZE + 2);
    try src_a.insert(testing.allocator, p0, 11);
    try src_a.insert(testing.allocator, p3, 22);

    try src_b.insert(testing.allocator, p3, 99);
    try src_b.insert(testing.allocator, p0 + 1, 77);

    // Warm dst with src_a
    try dst.copyFrom(testing.allocator, &src_a);

    // Copying src_b (same pages, equal count) must perform zero allocations
    var zero_alloc: FailingAllocator = .{ .fail_after = 0, .inner = testing.allocator };
    try dst.copyFrom(zero_alloc.allocator(), &src_b);
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_count);
    try testing.expectEqualSlices(EntityIdType, src_b.entities(), dst.entities());
    try testing.expectEqualSlices(TestValue, src_b.values(), dst.values());
    try testing.expect(!dst.contains(p0));

    // Copying empty store also performs zero allocations
    var empty_src: SparseSet(TestValue) = .empty;
    defer empty_src.deinit(testing.allocator);
    try dst.copyFrom(zero_alloc.allocator(), &empty_src);
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_count);
    try testing.expectEqual(@as(usize, 0), dst.count());
    try testing.expect(!dst.contains(p3));
}

test "SparseSet - copyFrom supports ZST components and self-copy no-op" {
    const Tag = struct {};
    var src: SparseSet(Tag) = .empty;
    defer src.deinit(testing.allocator);
    var dst: SparseSet(Tag) = .empty;
    defer dst.deinit(testing.allocator);

    try src.insert(testing.allocator, 10, .{});
    try src.insert(testing.allocator, 2050, .{});
    src.swapDense(0, 1);

    try dst.copyFrom(testing.allocator, &src);
    try testing.expectEqualSlices(EntityIdType, src.entities(), dst.entities());
    try testing.expectEqual(@as(usize, 2), dst.values().len);
    try testing.expectEqual(@as(?usize, 0), dst.indexOf(2050));
    try testing.expectEqual(@as(?usize, 1), dst.indexOf(10));

    // Self-copy is a no-op with zero allocations and unchanged structuralVersion
    const version_before = dst.structuralVersion();
    var zero_alloc: FailingAllocator = .{ .fail_after = 0, .inner = testing.allocator };
    try dst.copyFrom(zero_alloc.allocator(), &dst);
    try testing.expectEqual(@as(usize, 0), zero_alloc.alloc_count);
    try testing.expectEqual(version_before, dst.structuralVersion());
    try testing.expectEqualSlices(EntityIdType, src.entities(), dst.entities());
}

test "SparseSet - copyFrom maintains strong OOM atomicity across every allocation point" {
    var src: SparseSet(TestValue) = .empty;
    defer src.deinit(testing.allocator);

    const p2: EntityIdType = @intCast(2 * SparseSet(TestValue).PAGE_SIZE + 1);
    const p5: EntityIdType = @intCast(5 * SparseSet(TestValue).PAGE_SIZE + 4);
    try src.insert(testing.allocator, 10, 100);
    try src.insert(testing.allocator, p2, 200);
    try src.insert(testing.allocator, p5, 500);

    for (0..8) |fail_after| {
        var dst: SparseSet(TestValue) = .empty;
        defer dst.deinit(testing.allocator);

        try dst.insert(testing.allocator, 1, 42);
        const version_before = dst.structuralVersion();

        var fail_alloc: FailingAllocator = .{ .fail_after = fail_after, .inner = testing.allocator };
        const result = dst.copyFrom(fail_alloc.allocator(), &src);

        if (result) |_| {
            try testing.expectEqualSlices(EntityIdType, src.entities(), dst.entities());
            try testing.expectEqualSlices(TestValue, src.values(), dst.values());
            try testing.expect(!dst.contains(1));
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 1), dst.count());
            try testing.expectEqual(@as(TestValue, 42), dst.get(1).?.*);
            try testing.expect(!dst.contains(10));
            try testing.expect(!dst.contains(p2));
            try testing.expect(!dst.contains(p5));
            try testing.expectEqual(version_before, dst.structuralVersion());
        }
    }
}
