//! Comptime-strippable, runtime-level-controlled debug logging for zecs.
//!
//! - In all release optimize modes (`ReleaseSafe`, `ReleaseFast`, `ReleaseSmall`),
//!   logging is completely compiled out (`compiled_in == false`, zero bytes of
//!   module state, zero format strings or `std.log` references emitted) unless
//!   explicitly opted in via `-Denable_logging=true` /
//!   `b.dependency("zecs", .{ .enable_logging = true })`.
//! - In `Debug` builds (`compiled_in == true`), logging defaults to `.off`
//!   (opt-in) and can be toggled dynamically at runtime via `setLevel(...)` and
//!   optionally focused on specific ECS subsystems via `setCategories(...)`, or
//!   pre-enabled at build time via `-Dlog_level=debug|trace`.
//! - Routes through `std.log.scoped(.zecs)` so the host application's
//!   `std.options.logFn` controls output formatting/destination, with an
//!   optional `setSink(...)` callback for tests or direct capture.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

/// Scoped `std.log` namespace used for all default zecs log emission.
pub const scoped_log = std.log.scoped(.zecs);

/// Ordered verbosity levels for zecs logging.
pub const Level = enum(u8) {
    off = 0,
    err = 1,
    warn = 2,
    info = 3,
    debug = 4,
    trace = 5,

    pub fn asText(self: Level) []const u8 {
        return switch (self) {
            .off => "off",
            .err => "err",
            .warn => "warn",
            .info => "info",
            .debug => "debug",
            .trace => "trace",
        };
    }
};

/// ECS subsystem categories for grep-friendly prefixes and optional filtering.
pub const Category = enum(u4) {
    world = 0,
    entity = 1,
    store = 2,
    group = 3,
    commands = 4,
    event = 5,
    schedule = 6,
    executor = 7,
    clock = 8,
};

const CategoryMask = u16;

fn categoryBit(comptime cat: Category) CategoryMask {
    return @as(CategoryMask, 1) << @backingInt(cat);
}

fn categoryBitRuntime(cat: Category) CategoryMask {
    return @as(CategoryMask, 1) << @backingInt(cat);
}

/// Set of enabled subsystem categories. Defaults to all disabled when `.{}` is
/// constructed, making selective focus concise:
/// `ecs.log.setCategories(.{ .group = true, .commands = true });`
/// Use `CategorySet.all` (the runtime default) to enable every subsystem.
pub const CategorySet = struct {
    world: bool = false,
    entity: bool = false,
    store: bool = false,
    group: bool = false,
    commands: bool = false,
    event: bool = false,
    schedule: bool = false,
    executor: bool = false,
    clock: bool = false,

    pub const all: CategorySet = .{
        .world = true,
        .entity = true,
        .store = true,
        .group = true,
        .commands = true,
        .event = true,
        .schedule = true,
        .executor = true,
        .clock = true,
    };

    pub const none: CategorySet = .{};

    pub fn toMask(self: CategorySet) CategoryMask {
        const enum_info = @typeInfo(Category).@"enum";
        var mask: CategoryMask = 0;
        inline for (enum_info.field_names, enum_info.field_values) |name, value| {
            if (@field(self, name)) {
                mask |= @as(CategoryMask, 1) << value;
            }
        }
        return mask;
    }

    pub fn fromMask(mask: CategoryMask) CategorySet {
        const enum_info = @typeInfo(Category).@"enum";
        var set: CategorySet = .{};
        inline for (enum_info.field_names, enum_info.field_values) |name, value| {
            @field(set, name) = (mask & (@as(CategoryMask, 1) << value)) != 0;
        }
        return set;
    }
};

const all_categories_mask: CategoryMask = CategorySet.all.toMask();

/// Whether debug logging is compiled into this build.
pub const compiled_in: bool = build_options.enable_logging;

/// Initial runtime log level configured at build time (`-Dlog_level=...`).
/// Always `.off` when `compiled_in == false`.
pub const default_level: Level = if (compiled_in)
    @field(Level, @tagName(build_options.log_level))
else
    .off;

/// Optional custom log sink for tests or embedding into an in-game console
/// without replacing the process-wide `std.options.logFn`.
pub const SinkFn = *const fn (level: Level, category: Category, message: []const u8) void;

var runtime_level: if (compiled_in) std.atomic.Value(u8) else void =
    if (compiled_in) .init(@backingInt(default_level)) else {};

var enabled_categories: if (compiled_in) std.atomic.Value(CategoryMask) else void =
    if (compiled_in) .init(all_categories_mask) else {};

var custom_sink: if (compiled_in) std.atomic.Value(?SinkFn) else void =
    if (compiled_in) .init(null) else {};

/// Set the active runtime logging level. Compiled out to a no-op when `!compiled_in`.
pub inline fn setLevel(level: Level) void {
    if (comptime !compiled_in) return;
    runtime_level.store(@backingInt(level), .release);
}

/// Return the current active logging level. Always `.off` when `!compiled_in`.
pub inline fn getLevel() Level {
    if (comptime !compiled_in) return .off;
    return @fromBackingInt(@intCast(runtime_level.load(.acquire)));
}

/// Replace the active subsystem category filter. No-op when `!compiled_in`.
pub inline fn setCategories(set: CategorySet) void {
    if (comptime !compiled_in) return;
    enabled_categories.store(set.toMask(), .release);
}

/// Read the active subsystem category filter. Always `.none` when `!compiled_in`.
pub inline fn getCategories() CategorySet {
    if (comptime !compiled_in) return .none;
    return CategorySet.fromMask(enabled_categories.load(.acquire));
}

/// Enable a single subsystem category in the runtime filter.
pub inline fn enableCategory(cat: Category) void {
    if (comptime !compiled_in) return;
    _ = enabled_categories.fetchOr(categoryBitRuntime(cat), .acq_rel);
}

/// Disable a single subsystem category in the runtime filter.
pub inline fn disableCategory(cat: Category) void {
    if (comptime !compiled_in) return;
    _ = enabled_categories.fetchAnd(~categoryBitRuntime(cat), .acq_rel);
}

/// Install or clear (`null`) a custom log sink. No-op when `!compiled_in`.
pub inline fn setSink(sink: ?SinkFn) void {
    if (comptime !compiled_in) return;
    custom_sink.store(sink, .release);
}

/// Returns true iff logging is compiled in, `level` is at or below the active
/// runtime level, and `category` is enabled. Folds to `comptime false` when
/// `!compiled_in` or `level == .off`.
pub inline fn isEnabled(comptime level: Level, comptime category: Category) bool {
    if (comptime !compiled_in or level == .off) return false;
    if (@backingInt(level) > runtime_level.load(.monotonic)) return false;
    return (enabled_categories.load(.monotonic) & comptime categoryBit(category)) != 0;
}

/// Core emission entry point. Compiles to nothing when `!compiled_in` or `level == .off`.
pub inline fn emit(
    comptime level: Level,
    comptime category: Category,
    comptime format: []const u8,
    args: anytype,
) void {
    if (comptime !compiled_in or level == .off) return;
    if (@backingInt(level) > runtime_level.load(.monotonic)) return;
    if ((enabled_categories.load(.monotonic) & comptime categoryBit(category)) == 0) return;
    emitCold(level, category, format, args);
}

pub inline fn err(comptime category: Category, comptime format: []const u8, args: anytype) void {
    emit(.err, category, format, args);
}

pub inline fn warn(comptime category: Category, comptime format: []const u8, args: anytype) void {
    emit(.warn, category, format, args);
}

pub inline fn info(comptime category: Category, comptime format: []const u8, args: anytype) void {
    emit(.info, category, format, args);
}

pub inline fn debug(comptime category: Category, comptime format: []const u8, args: anytype) void {
    emit(.debug, category, format, args);
}

pub inline fn trace(comptime category: Category, comptime format: []const u8, args: anytype) void {
    emit(.trace, category, format, args);
}

fn emitCold(
    comptime level: Level,
    comptime category: Category,
    comptime format: []const u8,
    args: anytype,
) void {
    @branchHint(.cold);
    if (custom_sink.load(.acquire)) |sink| {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, format, args) catch blk: {
            const suffix = "...";
            const usable = buf.len - suffix.len;
            var writer: std.Io.Writer = .fixed(buf[0..usable]);
            writer.print(format, args) catch {};
            const n = writer.end;
            @memcpy(buf[n .. n + suffix.len], suffix);
            break :blk buf[0 .. n + suffix.len];
        };
        sink(level, category, msg);
        return;
    }

    const prefix = comptime "[" ++ @tagName(category) ++ "] ";
    switch (level) {
        .off => unreachable,
        .err => scoped_log.err(prefix ++ format, args),
        .warn => scoped_log.warn(prefix ++ format, args),
        .info => scoped_log.info(prefix ++ format, args),
        .debug => scoped_log.debug(prefix ++ format, args),
        .trace => scoped_log.debug("[trace]" ++ prefix ++ format, args),
    }
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

const TestCapture = struct {
    const Entry = struct {
        level: Level,
        category: Category,
        len: usize,
        buf: [512]u8,

        fn slice(self: *const Entry) []const u8 {
            return self.buf[0..self.len];
        }
    };

    var lock_flag: std.atomic.Value(bool) = .init(false);
    var count: usize = 0;
    var entries: [256]Entry = undefined;

    fn lock() void {
        while (lock_flag.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock() void {
        lock_flag.store(false, .release);
    }

    fn reset() void {
        lock();
        defer unlock();
        count = 0;
    }

    fn sink(level: Level, category: Category, message: []const u8) void {
        lock();
        defer unlock();
        if (count < entries.len) {
            var e: Entry = .{
                .level = level,
                .category = category,
                .len = @min(message.len, 512),
                .buf = undefined,
            };
            @memcpy(e.buf[0..e.len], message[0..e.len]);
            entries[count] = e;
        }
        count += 1;
    }

    fn hasMatch(level: ?Level, category: ?Category, needle: []const u8) bool {
        lock();
        defer unlock();
        const n = @min(count, entries.len);
        for (entries[0..n]) |*e| {
            if (level) |lvl| if (e.level != lvl) continue;
            if (category) |cat| if (e.category != cat) continue;
            if (std.mem.indexOf(u8, e.slice(), needle) != null) return true;
        }
        return false;
    }
};

test "log - compile-time stripping guarantees zero state and no-op behavior when disabled" {
    try testing.expectEqual(build_options.enable_logging, compiled_in);

    if (comptime !compiled_in) {
        try testing.expectEqual(void, @TypeOf(runtime_level));
        try testing.expectEqual(void, @TypeOf(enabled_categories));
        try testing.expectEqual(void, @TypeOf(custom_sink));
        try testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(runtime_level)));
        try testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(enabled_categories)));
        try testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(custom_sink)));
        try testing.expectEqual(Level.off, default_level);
        try testing.expectEqual(Level.off, getLevel());
        try testing.expectEqual(CategorySet.none, getCategories());

        TestCapture.reset();
        setSink(TestCapture.sink);
        setLevel(.trace);
        setCategories(.all);
        try testing.expectEqual(Level.off, getLevel());
        try testing.expect(!isEnabled(.err, .world));
        try testing.expect(!isEnabled(.trace, .schedule));

        err(.world, "should compile out {d}", .{1});
        warn(.entity, "should compile out {d}", .{2});
        info(.store, "should compile out {d}", .{3});
        debug(.schedule, "should compile out {d}", .{4});
        trace(.group, "should compile out {d}", .{5});
        try testing.expectEqual(@as(usize, 0), TestCapture.count);
    } else {
        try testing.expectEqual(default_level, getLevel());
        try testing.expectEqual(CategorySet.all, getCategories());
    }
}

test "log - runtime level filtering across off/err/warn/info/debug/trace" {
    if (comptime !compiled_in) return;

    const prev_level = getLevel();
    const prev_cats = getCategories();
    defer {
        setSink(null);
        setCategories(prev_cats);
        setLevel(prev_level);
    }

    setCategories(.all);
    setSink(TestCapture.sink);

    const levels = [_]Level{ .off, .err, .warn, .info, .debug, .trace };
    for (levels) |active| {
        TestCapture.reset();
        setLevel(active);
        try testing.expectEqual(active, getLevel());

        err(.world, "m_err", .{});
        warn(.world, "m_warn", .{});
        info(.world, "m_info", .{});
        debug(.world, "m_debug", .{});
        trace(.world, "m_trace", .{});

        try testing.expectEqual(@as(usize, @backingInt(active)), TestCapture.count);
    }
}

test "log - subsystem category filtering and truncation" {
    if (comptime !compiled_in) return;

    const prev_level = getLevel();
    const prev_cats = getCategories();
    defer {
        setSink(null);
        setCategories(prev_cats);
        setLevel(prev_level);
    }

    setSink(TestCapture.sink);
    setLevel(.trace);

    // Filter down to only .group and .commands
    setCategories(.{ .group = true, .commands = true });
    TestCapture.reset();

    debug(.world, "world_msg", .{});
    debug(.group, "group_msg", .{});
    trace(.commands, "cmds_msg", .{});
    trace(.schedule, "sched_msg", .{});

    try testing.expectEqual(@as(usize, 2), TestCapture.count);
    try testing.expect(TestCapture.hasMatch(.debug, .group, "group_msg"));
    try testing.expect(TestCapture.hasMatch(.trace, .commands, "cmds_msg"));
    try testing.expect(!TestCapture.hasMatch(null, .world, "world_msg"));
    try testing.expect(!TestCapture.hasMatch(null, .schedule, "sched_msg"));

    // Toggle individual categories
    enableCategory(.schedule);
    disableCategory(.group);
    TestCapture.reset();

    debug(.group, "group_off", .{});
    debug(.schedule, "sched_on", .{});
    try testing.expectEqual(@as(usize, 1), TestCapture.count);
    try testing.expect(TestCapture.hasMatch(.debug, .schedule, "sched_on"));

    // Long message truncation (> 512 bytes) ends with "..."
    setCategories(.all);
    TestCapture.reset();
    const long_str: [600]u8 = @splat('x');
    info(.world, "{s}", .{&long_str});
    try testing.expectEqual(@as(usize, 1), TestCapture.count);
    const recorded = TestCapture.entries[0].slice();
    try testing.expectEqual(@as(usize, 512), recorded.len);
    try testing.expect(std.mem.endsWith(u8, recorded, "..."));
}

test "log - end-to-end ECS inner workings emit logs across subsystems" {
    if (comptime !compiled_in) return;

    const SparseSet = @import("store/sparse_set.zig").SparseSet;
    const Singleton = @import("store/singleton.zig").Singleton;
    const FullOwning = @import("group/group.zig").FullOwning;
    const World = @import("world.zig").World;
    const Commands = @import("command/commands.zig").Commands;
    const EventQueue = @import("event/event_queue.zig").EventQueue;
    const FixedClock = @import("time/fixed_clock.zig").FixedClock;
    const access = @import("schedule/access.zig");
    const schedule_mod = @import("schedule/schedule.zig");

    const Pos = struct { x: f32, y: f32 };
    const Vel = struct { dx: f32, dy: f32 };
    const TickEv = struct { n: u32 };
    const Stores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        events: Singleton(EventQueue(TickEv)),
    };
    const Groups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    const W = World(.{ .stores = Stores, .groups = Groups });
    const Ctx = struct { dt: f32 };

    const SpawnSys = struct {
        ran: bool = false,
        pub fn run(self: *@This(), cmds: *Commands(Stores), evs: access.EventWriter(TickEv)) !void {
            if (self.ran) return;
            self.ran = true;
            const e = try cmds.spawn();
            try cmds.add(e, .pos, .{ .x = 1, .y = 2 });
            try cmds.add(e, .vel, .{ .dx = 3, .dy = 4 });
            try evs.push(.{ .n = 1 });
        }
    };
    const MoveSys = struct {
        pub fn run(
            ctx: Ctx,
            movers: access.Group(.movers, .{ .pos = access.Write(Pos), .vel = access.Read(Vel) }),
            evs: access.EventReader(TickEv),
        ) void {
            _ = evs.items();
            const g = movers.slice();
            for (g.pos, g.vel) |*p, v| {
                p.x += v.dx * ctx.dt;
                p.y += v.dy * ctx.dt;
            }
        }
    };
    const Sched = schedule_mod.Schedule(W, Ctx, .{
        schedule_mod.stage(.spawn, .{SpawnSys}),
        schedule_mod.stage(.move, .{MoveSys}),
    });

    const prev_level = getLevel();
    const prev_cats = getCategories();
    defer {
        setSink(null);
        setCategories(prev_cats);
        setLevel(prev_level);
    }

    setCategories(.all);
    setSink(TestCapture.sink);
    setLevel(.trace);
    TestCapture.reset();

    var world = W.init(testing.allocator);
    defer world.deinit();

    const stale = try world.createEntity();
    try world.destroyEntity(stale);
    // Trigger stale entity warning with root-cause reason
    try testing.expectError(error.StaleEntity, world.addComponent(stale, .pos, .{ .x = 0, .y = 0 }));

    var sched = try Sched.init(testing.allocator);
    defer sched.deinit();

    var clock = FixedClock.init(0.5, 2);
    clock.accumulate(5.0); // triggers debt clamp warning
    while (clock.step()) {
        try sched.runSingleThreaded(&world, .{ .dt = clock.step_dt });
    }

    // Also exercise multi-threaded runner
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(2) });
    defer threaded.deinit();
    try sched.runMultiThreaded(&world, .{ .dt = 0.5 }, threaded.io());

    try testing.expect(TestCapture.hasMatch(.info, .world, "World.init"));
    try testing.expect(TestCapture.hasMatch(.debug, .world, "World.createEntity"));
    try testing.expect(TestCapture.hasMatch(.warn, .world, "destroyed"));
    try testing.expect(TestCapture.hasMatch(.trace, .commands, "Commands.spawn"));
    try testing.expect(TestCapture.hasMatch(.trace, .entity, "EntityReserver.reserve"));
    try testing.expect(TestCapture.hasMatch(.trace, .store, "SparseSet("));
    try testing.expect(TestCapture.hasMatch(.trace, .group, "packEntity"));
    try testing.expect(TestCapture.hasMatch(.trace, .event, "EventQueue("));
    try testing.expect(TestCapture.hasMatch(.info, .schedule, "Schedule.init"));
    try testing.expect(TestCapture.hasMatch(.debug, .schedule, "Schedule.stage("));
    try testing.expect(TestCapture.hasMatch(.debug, .executor, "TaskDagRunner"));
    try testing.expect(TestCapture.hasMatch(.warn, .clock, "clamped"));
}
