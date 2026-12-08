const std = @import("std");
pub const StoreKind = @import("store_kind.zig").StoreKind;

/// World-level single-value storage.
///
/// Stores `T` directly (`@sizeOf(Singleton(T)) == @sizeOf(T)`). Use Zig's native
/// optional type (`Singleton(?T)`) when absence is valid.
pub fn Singleton(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const store_kind: StoreKind = .singleton;
        pub const Elem = T;

        value: T,

        /// Construct directly from an explicit initial value (ideal for tests).
        pub fn initValue(value: T) Self {
            return .{ .value = value };
        }

        /// Comptime-resolved initialization used by World.init:
        ///   1. Optional `?U`                      -> `null`
        ///   2. Declares `.empty`                  -> `T.empty`
        ///   3. Declares `init()`/`init(Allocator)`-> calls it
        ///   4. Default-initializable type         -> `.{}`
        ///   5. Otherwise                          -> `@compileError`
        pub fn init(allocator: std.mem.Allocator) Self {
            if (comptime @typeInfo(T) == .optional) {
                return .{ .value = null };
            }
            if (comptime isContainer(T) and @hasDecl(T, "empty")) {
                return .{ .value = T.empty };
            }
            if (comptime isContainer(T) and @hasDecl(T, "init") and @typeInfo(@TypeOf(T.init)) == .@"fn") {
                const param_types = @typeInfo(@TypeOf(T.init)).@"fn".param_types;
                if (comptime param_types.len == 0) {
                    return .{ .value = T.init() };
                } else if (comptime param_types.len == 1 and isAllocatorParam(param_types[0])) {
                    return .{ .value = T.init(allocator) };
                }
            }
            if (comptime canDefaultInit(T)) {
                return .{ .value = .{} };
            }
            @compileError("Singleton(" ++ @typeName(T) ++ ") cannot be default-initialized: add default field values, declare .empty or init(allocator), or use Singleton(?" ++ @typeName(T) ++ ")");
        }

        /// Automatically cleans up inner types that declare `deinit()` or
        /// `deinit(allocator)` (including when wrapped inside `Singleton(?U)`).
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            deinitValue(T, &self.value, allocator);
        }

        pub fn get(self: *const Self) *const T {
            return &self.value;
        }

        pub fn getMut(self: *Self) *T {
            return &self.value;
        }

        pub fn set(self: *Self, value: T) void {
            self.value = value;
        }
    };
}

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn isAllocatorParam(comptime maybe_param: ?type) bool {
    return if (maybe_param) |P| P == std.mem.Allocator else false;
}

fn canDefaultInit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            inline for (info.field_attrs) |attr| {
                if (attr.default_value_ptr == null) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn deinitValue(comptime U: type, ptr: *U, allocator: std.mem.Allocator) void {
    if (comptime @typeInfo(U) == .optional) {
        const Child = @typeInfo(U).optional.child;
        if (ptr.*) |*inner| {
            deinitValue(Child, inner, allocator);
        }
        return;
    }
    if (comptime isContainer(U) and @hasDecl(U, "deinit") and @typeInfo(@TypeOf(U.deinit)) == .@"fn") {
        const param_types = @typeInfo(@TypeOf(U.deinit)).@"fn".param_types;
        if (comptime param_types.len == 1) {
            ptr.deinit();
        } else if (comptime param_types.len == 2 and isAllocatorParam(param_types[1])) {
            ptr.deinit(allocator);
        } else {
            @compileError("Singleton(" ++ @typeName(U) ++ "): unsupported deinit signature; expected deinit() or deinit(Allocator)");
        }
    }
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

test "Singleton - size matches inner T exactly" {
    const Wallet = struct { gold: u32 = 0, gems: u16 = 0 };
    try testing.expectEqual(@sizeOf(Wallet), @sizeOf(Singleton(Wallet)));
    try testing.expectEqual(@sizeOf(?u32), @sizeOf(Singleton(?u32)));
    try testing.expectEqual(StoreKind.singleton, Singleton(Wallet).store_kind);
    try testing.expectEqual(Wallet, Singleton(Wallet).Elem);
}

test "Singleton - non-optional struct with defaults provides direct access" {
    const Wallet = struct { gold: u32 = 10 };
    var s = Singleton(Wallet).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 10), s.get().gold);
    s.getMut().gold += 25;
    try testing.expectEqual(@as(u32, 35), s.get().gold);

    s.set(.{ .gold = 100 });
    try testing.expectEqual(@as(u32, 100), s.get().gold);

    const const_s: *const Singleton(Wallet) = &s;
    try testing.expectEqual(@as(u32, 100), const_s.get().gold);
}

test "Singleton - initValue works for types without defaults" {
    const Config = struct { width: u32, height: u32 };
    var s = Singleton(Config).initValue(.{ .width = 1920, .height = 1080 });
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 1920), s.get().width);
    try testing.expectEqual(@as(u32, 1080), s.get().height);
}

test "Singleton - optional Singleton(?T) starts null and updates cleanly" {
    var s = Singleton(?u32).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(?u32, null), s.get().*);
    s.set(42);
    try testing.expectEqual(@as(?u32, 42), s.get().*);
    s.set(null);
    try testing.expectEqual(@as(?u32, null), s.get().*);
}

test "Singleton - unmanaged .empty inner type cleaned up via deinit(allocator)" {
    var s = Singleton(std.ArrayList(u32)).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try s.getMut().append(testing.allocator, 1);
    try s.getMut().append(testing.allocator, 2);
    try testing.expectEqual(@as(usize, 2), s.get().items.len);
}

test "Singleton - optional unmanaged inner type cleaned up when non-null" {
    var s = Singleton(?std.ArrayList(u32)).init(testing.allocator);
    defer s.deinit(testing.allocator);

    var list: std.ArrayList(u32) = .empty;
    try list.append(testing.allocator, 99);
    s.set(list);
    try testing.expectEqual(@as(u32, 99), s.get().*.?.items[0]);
}

test "Singleton - managed init(allocator)/deinit() inner type cleaned up" {
    const Managed = struct {
        allocator: std.mem.Allocator,
        buf: []u8,

        pub fn init(allocator: std.mem.Allocator) @This() {
            const buf = allocator.alloc(u8, 16) catch unreachable;
            return .{ .allocator = allocator, .buf = buf };
        }

        pub fn deinit(self: *@This()) void {
            self.allocator.free(self.buf);
        }
    };

    var s = Singleton(Managed).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 16), s.get().buf.len);
}

test "Singleton - default-initializable struct with 1-arg non-allocator init uses defaults" {
    const GameState = struct {
        seed: u64 = 7,
        score: u32 = 0,

        pub fn init(seed: u64) @This() {
            return .{ .seed = seed, .score = 100 };
        }
    };

    var s = Singleton(GameState).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u64, 7), s.get().seed);
    try testing.expectEqual(@as(u32, 0), s.get().score);
}

test "Singleton - default-initializable struct with 2-arg init uses defaults" {
    const GameState = struct {
        seed: u64 = 11,
        level: u8 = 1,

        pub fn init(seed: u64, level: u8) @This() {
            return .{ .seed = seed, .level = level };
        }
    };

    var s = Singleton(GameState).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u64, 11), s.get().seed);
    try testing.expectEqual(@as(u8, 1), s.get().level);
}

test "Singleton - default-initializable struct with anytype init uses defaults" {
    const GenericInit = struct {
        value: u32 = 42,

        pub fn init(v: anytype) @This() {
            return .{ .value = @intCast(v) };
        }
    };

    var s = Singleton(GenericInit).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 42), s.get().value);
}

test "Singleton - default-initializable struct with non-function init decl uses defaults" {
    const NonFnInit = struct {
        pub const init: u32 = 1;
        value: u32 = 99,
    };

    var s = Singleton(NonFnInit).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 99), s.get().value);
}

test "Singleton - zero-arg init() takes precedence over default field values" {
    const CustomInit = struct {
        value: u32 = 10,

        pub fn init() @This() {
            return .{ .value = 777 };
        }
    };

    var s = Singleton(CustomInit).init(testing.allocator);
    defer s.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 777), s.get().value);
}
