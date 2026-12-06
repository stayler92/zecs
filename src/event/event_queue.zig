const std = @import("std");
const log = @import("../log.zig");

/// Unmanaged generic multi-reader event queue.
///
/// Designed to live inside `Singleton(EventQueue(T))` on a `World`:
/// - Zero-allocation empty state via `.empty` (auto-detected by `Singleton`).
/// - Multiple independent readers iterate non-destructively via `items()`.
/// - Explicit consumer-controlled reset via `clearRetainingCapacity()` or
///   O(1) double-buffer swap via `swap()`, preserving edge events across
///   zero-step fixed-timestep frames and preventing double reads on multi-step frames.
pub fn EventQueue(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const is_event_queue = true;
        pub const Elem = T;

        list: std.ArrayList(T),

        pub const empty: Self = .{ .list = .empty };

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.list.deinit(allocator);
        }

        pub fn push(self: *Self, allocator: std.mem.Allocator, value: T) std.mem.Allocator.Error!void {
            try self.list.append(allocator, value);
            log.trace(.event, "EventQueue({s}).push: len={d}", .{ @typeName(T), self.list.items.len });
        }

        pub fn appendSlice(self: *Self, allocator: std.mem.Allocator, slice: []const T) std.mem.Allocator.Error!void {
            try self.list.appendSlice(allocator, slice);
            if (slice.len > 0) {
                log.trace(.event, "EventQueue({s}).appendSlice: added={d}, len={d}", .{
                    @typeName(T),
                    slice.len,
                    self.list.items.len,
                });
            }
        }

        pub fn items(self: *const Self) []const T {
            return self.list.items;
        }

        pub fn len(self: *const Self) usize {
            return self.list.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.list.items.len == 0;
        }

        pub fn capacity(self: *const Self) usize {
            return self.list.capacity;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            const prev_len = self.list.items.len;
            self.list.clearRetainingCapacity();
            if (prev_len > 0) {
                log.trace(.event, "EventQueue({s}).clearRetainingCapacity: cleared={d}", .{
                    @typeName(T),
                    prev_len,
                });
            }
        }

        pub fn clearAndFree(self: *Self, allocator: std.mem.Allocator) void {
            const prev_len = self.list.items.len;
            const prev_cap = self.list.capacity;
            self.list.clearAndFree(allocator);
            log.trace(.event, "EventQueue({s}).clearAndFree: cleared={d}, freed_cap={d}", .{
                @typeName(T),
                prev_len,
                prev_cap,
            });
        }

        /// Swap backing buffers with another queue in O(1) (for double-buffered workflows).
        pub fn swap(self: *Self, other: *Self) void {
            const self_len = self.list.items.len;
            const other_len = other.list.items.len;
            std.mem.swap(std.ArrayList(T), &self.list, &other.list);
            log.trace(.event, "EventQueue({s}).swap: len {d} <-> {d}", .{
                @typeName(T),
                self_len,
                other_len,
            });
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const Singleton = @import("../store/singleton.zig").Singleton;

const DamageEvent = struct {
    target: u32,
    amount: i32,
};

test "EventQueue - empty queue allocates nothing" {
    var q: EventQueue(DamageEvent) = .empty;
    defer q.deinit(testing.allocator);

    try testing.expect(q.isEmpty());
    try testing.expectEqual(@as(usize, 0), q.len());
    try testing.expectEqual(@as(usize, 0), q.items().len);
    try testing.expectEqual(@as(usize, 0), q.capacity());
}

test "EventQueue - multiple readers observe all events non-destructively" {
    var q: EventQueue(DamageEvent) = .empty;
    defer q.deinit(testing.allocator);

    try q.push(testing.allocator, .{ .target = 1, .amount = 10 });
    try q.push(testing.allocator, .{ .target = 2, .amount = 25 });

    // Reader 1
    var sum1: i32 = 0;
    for (q.items()) |ev| sum1 += ev.amount;

    // Reader 2
    var sum2: i32 = 0;
    for (q.items()) |ev| sum2 += ev.amount;

    try testing.expectEqual(@as(i32, 35), sum1);
    try testing.expectEqual(@as(i32, 35), sum2);
    try testing.expectEqual(@as(usize, 2), q.len());
    try testing.expect(!q.isEmpty());
}

test "EventQueue - appendSlice preserves order, clearRetainingCapacity retains capacity, clearAndFree frees" {
    var q: EventQueue(u32) = .empty;
    defer q.deinit(testing.allocator);

    try q.push(testing.allocator, 1);
    try q.appendSlice(testing.allocator, &.{ 2, 3, 4 });

    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, q.items());
    const cap_before = q.capacity();
    try testing.expect(cap_before >= 4);

    q.clearRetainingCapacity();
    try testing.expect(q.isEmpty());
    try testing.expectEqual(@as(usize, 0), q.len());
    try testing.expectEqual(cap_before, q.capacity());

    q.clearAndFree(testing.allocator);
    try testing.expect(q.isEmpty());
    try testing.expectEqual(@as(usize, 0), q.capacity());
}

test "EventQueue - integrates with Singleton(.empty + deinit) with zero leaks" {
    var s = Singleton(EventQueue(DamageEvent)).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try s.getMut().push(testing.allocator, .{ .target = 7, .amount = 50 });
    try testing.expectEqual(@as(usize, 1), s.get().len());
    try testing.expectEqual(@as(i32, 50), s.get().items()[0].amount);

    s.getMut().clearRetainingCapacity();
    try testing.expect(s.get().isEmpty());
}

test "EventQueue - swap exchanges buffers in O(1) for double-buffered frame pipelines" {
    var write_buf: EventQueue(u32) = .empty;
    var read_buf: EventQueue(u32) = .empty;
    defer write_buf.deinit(testing.allocator);
    defer read_buf.deinit(testing.allocator);

    try write_buf.push(testing.allocator, 10);
    try write_buf.push(testing.allocator, 20);

    read_buf.clearRetainingCapacity();
    read_buf.swap(&write_buf);

    try testing.expect(write_buf.isEmpty());
    try testing.expectEqualSlices(u32, &.{ 10, 20 }, read_buf.items());
}
