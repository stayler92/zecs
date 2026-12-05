const std = @import("std");
const builtin = @import("builtin");
const EntityIdType = @import("../entity/constants.zig").EntityIdType;
pub const StoreKind = @import("store_kind.zig").StoreKind;

/// Optional structural-change hook installed by GroupRuntime on full-owning
/// group member stores. Value-only insert must not invoke these callbacks.
/// `swapDense` never invokes them.
pub const GroupHook = struct {
    ctx: *anyopaque,
    field_id: u32,
    on_after_insert: *const fn (ctx: *anyopaque, field_id: u32, entity_id: EntityIdType) void,
    on_before_remove: *const fn (ctx: *anyopaque, field_id: u32, entity_id: EntityIdType) void,
};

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
        /// Installed by GroupRuntime during World.init. Null for ungrouped stores.
        group_hook: ?GroupHook,

        pub const empty: Self = .{
            .pages = .empty,
            .entity_ids = .empty,
            .values_storage = if (is_zst) {} else .empty,
            .structural_version = if (track_mutations) 0 else {},
            .group_hook = null,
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
        /// bump `structural_version`, or fire `group_hook`.
        ///
        /// Strong OOM safety: on allocation failure, the store is left completely unchanged.
        pub fn insert(
            self: *Self,
            allocator: std.mem.Allocator,
            entity_id: EntityIdType,
            value: T,
        ) error{ OutOfMemory, InvalidEntityId }!void {
            if (entity_id == EMPTY) return error.InvalidEntityId;

            const page_idx: usize = @intCast(entity_id >> PAGE_SHIFT);
            const offset: usize = @intCast(entity_id & PAGE_MASK);

            // Fast path: value-only update on existing entity.
            if (page_idx < self.pages.items.len) {
                if (self.pages.items[page_idx]) |page| {
                    const existing = page[offset];
                    if (existing != EMPTY) {
                        if (!is_zst) self.values_storage.items[@intCast(existing)] = value;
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
            }

            const dense_idx: EntityIdType = @intCast(self.entity_ids.items.len);
            self.entity_ids.appendAssumeCapacity(entity_id);
            if (!is_zst) self.values_storage.appendAssumeCapacity(value);
            self.pages.items[page_idx].?[offset] = dense_idx;
            self.bumpVersion();

            if (self.group_hook) |hook| {
                hook.on_after_insert(hook.ctx, hook.field_id, entity_id);
            }
        }

        /// O(1) swap-remove. Does not allocate. Returns true if removed, false if absent.
        pub fn remove(self: *Self, entity_id: EntityIdType) bool {
            if (!self.contains(entity_id)) return false;

            // Fire hook while the entity is still present and addressable via indexOf.
            if (self.group_hook) |hook| {
                hook.on_before_remove(hook.ctx, hook.field_id, entity_id);
            }

            const idx = self.indexOf(entity_id) orelse return false;
            self.sparseSlotPtr(entity_id).* = EMPTY;

            const last = self.entity_ids.items.len - 1;
            if (idx != last) {
                const last_eid = self.entity_ids.items[last];
                self.entity_ids.items[idx] = last_eid;
                if (!is_zst) self.values_storage.items[idx] = self.values_storage.items[last];
                self.sparseSlotPtr(last_eid).* = @intCast(idx);
            }
            _ = self.entity_ids.pop();
            if (!is_zst) _ = self.values_storage.pop();
            self.bumpVersion();
            return true;
        }

        /// Pure dense-slot permute: swaps `entity_ids`, `values`, and sparse indices.
        /// Does not invoke `group_hook`.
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
        }

        /// Bulk clear in O(count) time, retaining dense capacity and allocated sparse pages.
        /// Panics when a group hook is installed — use `World.clearGroup` instead.
        pub fn clearRetainingCapacity(self: *Self) void {
            if (self.group_hook != null) {
                @panic("SparseSet.clearRetainingCapacity on group-owned store; use World.clearGroup or per-entity remove/destroyEntity");
            }
            self.clearRetainingCapacityUnchecked();
        }

        /// Internal clear without the group-hook guard. For `GroupRuntime` / `World`
        /// multi-store clear paths that reset group size in sync.
        pub fn clearRetainingCapacityUnchecked(self: *Self) void {
            for (self.entity_ids.items) |eid| {
                self.sparseSlotPtr(eid).* = EMPTY;
            }
            self.entity_ids.clearRetainingCapacity();
            if (!is_zst) self.values_storage.clearRetainingCapacity();
            self.bumpVersion();
        }

        /// Release all sparse and dense heap memory, resetting the store to empty.
        /// Panics when a group hook is installed.
        pub fn clearAndFree(self: *Self, allocator: std.mem.Allocator) void {
            if (self.group_hook != null) {
                @panic("SparseSet.clearAndFree on group-owned store; use World.clearGroup or per-entity remove/destroyEntity");
            }
            for (self.pages.items) |maybe_page| {
                if (maybe_page) |page| allocator.destroy(page);
            }
            self.pages.clearAndFree(allocator);
            self.entity_ids.clearAndFree(allocator);
            if (!is_zst) self.values_storage.clearAndFree(allocator);
            self.bumpVersion();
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

const HookCounter = struct {
    after_insert: usize = 0,
    before_remove: usize = 0,
    last_entity: EntityIdType = 0,
    last_field_id: u32 = 0,

    fn onAfter(ctx: *anyopaque, field_id: u32, entity_id: EntityIdType) void {
        const self: *HookCounter = @ptrCast(@alignCast(ctx));
        self.after_insert += 1;
        self.last_entity = entity_id;
        self.last_field_id = field_id;
    }

    fn onBefore(ctx: *anyopaque, field_id: u32, entity_id: EntityIdType) void {
        const self: *HookCounter = @ptrCast(@alignCast(ctx));
        self.before_remove += 1;
        self.last_entity = entity_id;
        self.last_field_id = field_id;
    }
};

test "SparseSet - group_hook timing on insert, value update, remove, swapDense, clearUnchecked" {
    var set: SparseSet(TestValue) = .empty;
    defer set.deinit(testing.allocator);
    var counter: HookCounter = .{};

    const Watcher = struct {
        set: *SparseSet(TestValue),
        counter: *HookCounter,
        saw_on_insert: bool = false,
        saw_on_remove: bool = false,

        fn onAfter(ctx: *anyopaque, field_id: u32, entity_id: EntityIdType) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.counter.after_insert += 1;
            self.counter.last_entity = entity_id;
            self.counter.last_field_id = field_id;
            self.saw_on_insert = self.set.contains(entity_id) and self.set.indexOf(entity_id) != null;
        }

        fn onBefore(ctx: *anyopaque, field_id: u32, entity_id: EntityIdType) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.counter.before_remove += 1;
            self.counter.last_entity = entity_id;
            self.counter.last_field_id = field_id;
            self.saw_on_remove = self.set.contains(entity_id) and self.set.indexOf(entity_id) != null;
        }
    };

    var watcher: Watcher = .{ .set = &set, .counter = &counter };
    set.group_hook = .{
        .ctx = &watcher,
        .field_id = 7,
        .on_after_insert = Watcher.onAfter,
        .on_before_remove = Watcher.onBefore,
    };

    // Structural insert fires on_after_insert after commit
    try set.insert(testing.allocator, 5, 50);
    try testing.expectEqual(@as(usize, 1), counter.after_insert);
    try testing.expectEqual(@as(u32, 7), counter.last_field_id);
    try testing.expect(watcher.saw_on_insert);

    // Value-only insert does NOT fire hook
    try set.insert(testing.allocator, 5, 99);
    try testing.expectEqual(@as(usize, 1), counter.after_insert);
    try testing.expectEqual(@as(TestValue, 99), set.get(5).?.*);

    // swapDense does NOT fire hook
    try set.insert(testing.allocator, 9, 90);
    const inserts_before_swap = counter.after_insert;
    set.swapDense(0, 1);
    try testing.expectEqual(inserts_before_swap, counter.after_insert);
    try testing.expectEqual(@as(usize, 0), counter.before_remove);

    // remove fires on_before_remove while still addressable
    try testing.expect(set.remove(9));
    try testing.expectEqual(@as(usize, 1), counter.before_remove);
    try testing.expect(watcher.saw_on_remove);
    try testing.expect(!set.contains(9));

    // OOM insert does NOT fire hook
    var no_alloc: FailingAllocator = .{ .fail_after = 0, .inner = testing.allocator };
    const far_id: EntityIdType = @intCast(10 * SparseSet(TestValue).PAGE_SIZE);
    try testing.expectError(error.OutOfMemory, set.insert(no_alloc.allocator(), far_id, 1));
    try testing.expectEqual(inserts_before_swap, counter.after_insert);

    // clearRetainingCapacityUnchecked clears without panic
    set.clearRetainingCapacityUnchecked();
    try testing.expectEqual(@as(usize, 0), set.count());
    try testing.expect(!set.contains(5));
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
