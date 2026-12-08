const std = @import("std");

/// Returns a human-readable error message if `Bundle` is not a valid bundle struct
/// (either `.{}` empty tuple or a non-tuple struct with named fields), else `null`.
pub fn validateBundleMessage(comptime Bundle: type, comptime context: []const u8) ?[]const u8 {
    const info = @typeInfo(Bundle);
    if (info != .@"struct") {
        return context ++ ": expected a struct bundle (e.g. .{ .pos = ..., .vel = ... } or .{}), got " ++ @typeName(Bundle);
    }
    const s = info.@"struct";
    if (s.is_tuple and s.field_names.len > 0) {
        return context ++ ": bundle must use named fields (e.g. .{ .pos = ..., .vel = ... }), not a non-empty tuple";
    }
    return null;
}

/// Comptime-validates that `Bundle` is either an empty tuple `.{}` (0-component bundle)
/// or a non-tuple struct with named fields. Emits a `@compileError` otherwise.
pub fn validateBundleStruct(comptime Bundle: type, comptime context: []const u8) void {
    if (comptime validateBundleMessage(Bundle, context)) |msg| {
        @compileError(msg);
    }
}

/// Coerce a component value `val` (typed value, comptime literal, runtime anonymous
/// struct literal, partial struct literal relying on default field values, nested
/// anonymous struct/array/vector/optional/union, or `.{}` for ZSTs) into `Elem`.
pub fn coerceComponent(comptime Elem: type, val: anytype) Elem {
    const ValType = @TypeOf(val);
    if (ValType == Elem) return val;

    const elem_info = @typeInfo(Elem);
    const val_info = @typeInfo(ValType);

    // Optional target with non-null, non-optional source (e.g. `.{ .x = rx, .y = ry }` -> `?Pos`).
    if (elem_info == .optional and ValType != @TypeOf(null) and val_info != .optional) {
        return coerceComponent(elem_info.optional.child, val);
    }

    // Struct target from anonymous/named struct literal (including empty `.{}` for ZSTs
    // or all-defaulted structs, runtime field values, and nested anonymous structs).
    if (elem_info == .@"struct" and val_info == .@"struct") {
        const elem_s = elem_info.@"struct";
        const val_s = val_info.@"struct";

        if (!elem_s.is_tuple and (!val_s.is_tuple or val_s.field_names.len == 0)) {
            inline for (val_s.field_names) |vfname| {
                if (!@hasField(Elem, vfname)) {
                    @compileError("Unknown field '" ++ vfname ++ "' for component " ++ @typeName(Elem));
                }
            }
            if (elem_s.field_names.len == 0) {
                return .{};
            }
            var out: Elem = undefined;
            inline for (elem_s.field_names, elem_s.field_types, elem_s.field_attrs) |efname, FType, fattr| {
                if (@hasField(ValType, efname)) {
                    @field(out, efname) = coerceComponent(FType, @field(val, efname));
                } else if (fattr.default_value_ptr) |default_ptr| {
                    @field(out, efname) = @as(*const FType, @ptrCast(@alignCast(default_ptr))).*;
                } else {
                    @compileError("Missing required field '" ++ efname ++ "' for component " ++ @typeName(Elem));
                }
            }
            return out;
        }

        if (elem_s.is_tuple and val_s.is_tuple) {
            if (val_s.field_names.len != elem_s.field_names.len) {
                @compileError("Tuple length mismatch for component " ++ @typeName(Elem));
            }
            if (elem_s.field_names.len == 0) {
                return .{};
            }
            var out: Elem = undefined;
            inline for (elem_s.field_names, elem_s.field_types) |efname, FType| {
                @field(out, efname) = coerceComponent(FType, @field(val, efname));
            }
            return out;
        }
    }

    // Array target from tuple literal (supports runtime elements inside anonymous bundles).
    if (elem_info == .array and val_info == .@"struct" and val_info.@"struct".is_tuple) {
        const arr_info = elem_info.array;
        const val_s = val_info.@"struct";
        if (val_s.field_names.len != arr_info.len) {
            @compileError("Array length mismatch for component " ++ @typeName(Elem));
        }
        if (arr_info.len == 0) {
            return .{};
        }
        var out: Elem = undefined;
        inline for (val_s.field_names, 0..) |vfname, i| {
            out[i] = coerceComponent(arr_info.child, @field(val, vfname));
        }
        return out;
    }

    // Vector target from tuple literal (supports runtime elements inside anonymous bundles).
    if (elem_info == .vector and val_info == .@"struct" and val_info.@"struct".is_tuple) {
        const vec_info = elem_info.vector;
        const val_s = val_info.@"struct";
        if (val_s.field_names.len != vec_info.len) {
            @compileError("Vector length mismatch for component " ++ @typeName(Elem));
        }
        if (vec_info.len == 0) {
            return .{};
        }
        var out: Elem = undefined;
        inline for (val_s.field_names, 0..) |vfname, i| {
            out[i] = coerceComponent(vec_info.child, @field(val, vfname));
        }
        return out;
    }

    // Union target from single-field anonymous struct literal (supports runtime payloads).
    if (elem_info == .@"union" and val_info == .@"struct" and !val_info.@"struct".is_tuple and val_info.@"struct".field_names.len == 1) {
        const tag_name = val_info.@"struct".field_names[0];
        if (!@hasField(Elem, tag_name)) {
            @compileError("Unknown union field '" ++ tag_name ++ "' for component " ++ @typeName(Elem));
        }
        return @unionInit(Elem, tag_name, coerceComponent(@FieldType(Elem, tag_name), @field(val, tag_name)));
    }

    // Standard Zig coercion (scalars, comptime_int/float, enum literals, null, optionals, etc.).
    const coerced: Elem = val;
    return coerced;
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

test "bundle - validateBundleMessage accepts empty tuple and named structs, rejects non-empty tuples and non-structs" {
    try testing.expect(comptime validateBundleMessage(@TypeOf(.{}), "Test") == null);
    try testing.expect(comptime validateBundleMessage(struct {}, "Test") == null);
    try testing.expect(comptime validateBundleMessage(struct { pos: i32, vel: f32 }, "Test") == null);

    const msg_tuple = comptime validateBundleMessage(@TypeOf(.{ @as(i32, 1), @as(i32, 2) }), "World.spawn");
    try testing.expect(msg_tuple != null);
    try testing.expect(std.mem.indexOf(u8, msg_tuple.?, "World.spawn") != null);
    try testing.expect(std.mem.indexOf(u8, msg_tuple.?, "tuple") != null);

    const msg_scalar = comptime validateBundleMessage(u32, "Commands.addBundle");
    try testing.expect(msg_scalar != null);
    try testing.expect(std.mem.indexOf(u8, msg_scalar.?, "Commands.addBundle") != null);
}

test "bundle - coerceComponent handles typed structs and runtime anonymous struct literals" {
    const Pos = struct { x: f32, y: f32 };

    const typed = coerceComponent(Pos, Pos{ .x = 1.5, .y = 2.5 });
    try testing.expectEqual(@as(f32, 1.5), typed.x);
    try testing.expectEqual(@as(f32, 2.5), typed.y);

    const comptime_anon = coerceComponent(Pos, .{ .x = 3, .y = 4.5 });
    try testing.expectEqual(@as(f32, 3.0), comptime_anon.x);
    try testing.expectEqual(@as(f32, 4.5), comptime_anon.y);

    var rx: f32 = 10.0;
    rx += 0.25;
    var ry: f32 = 20.0;
    ry += 0.75;
    const runtime_anon = coerceComponent(Pos, .{ .x = rx, .y = ry });
    try testing.expectEqual(@as(f32, 10.25), runtime_anon.x);
    try testing.expectEqual(@as(f32, 20.75), runtime_anon.y);
}

test "bundle - coerceComponent fills defaulted fields and supports nested structs" {
    const Vec2 = struct { x: f32 = 0, y: f32 = 0 };
    const Transform = struct {
        pos: Vec2,
        scale: f32 = 1.0,
        rotation: f32 = 0.0,
    };

    var rx: f32 = 5.0;
    rx += 1.0;

    const t1 = coerceComponent(Transform, .{
        .pos = .{ .x = rx },
    });
    try testing.expectEqual(@as(f32, 6.0), t1.pos.x);
    try testing.expectEqual(@as(f32, 0.0), t1.pos.y);
    try testing.expectEqual(@as(f32, 1.0), t1.scale);
    try testing.expectEqual(@as(f32, 0.0), t1.rotation);

    const t2 = coerceComponent(Transform, .{
        .pos = .{ .x = 2, .y = 3 },
        .scale = 2.5,
    });
    try testing.expectEqual(@as(f32, 2.0), t2.pos.x);
    try testing.expectEqual(@as(f32, 3.0), t2.pos.y);
    try testing.expectEqual(@as(f32, 2.5), t2.scale);
    try testing.expectEqual(@as(f32, 0.0), t2.rotation);

    const all_default = coerceComponent(Vec2, .{});
    try testing.expectEqual(@as(f32, 0.0), all_default.x);
    try testing.expectEqual(@as(f32, 0.0), all_default.y);
}

test "bundle - coerceComponent handles scalars, enums, optionals, arrays, vectors, unions, and ZSTs" {
    const Mode = enum { idle, active };
    const ActiveTag = struct {};
    const Pos = struct { x: f32, y: f32 };
    const AlignedVec = struct { v: @Vector(4, f32) align(16) };
    const Payload = union(enum) { none: void, pos: Pos };

    try testing.expectEqual(@as(i32, 42), coerceComponent(i32, 42));
    try testing.expectEqual(@as(f64, 3.5), coerceComponent(f64, 3.5));
    try testing.expectEqual(Mode.active, coerceComponent(Mode, .active));
    try testing.expectEqual(@as(?i32, null), coerceComponent(?i32, null));
    try testing.expectEqual(@as(?i32, 7), coerceComponent(?i32, 7));

    var rx: f32 = 2.0;
    rx += 1.0;

    const opt_pos = coerceComponent(?Pos, .{ .x = rx, .y = 4 });
    try testing.expect(opt_pos != null);
    try testing.expectEqual(@as(f32, 3.0), opt_pos.?.x);
    try testing.expectEqual(@as(f32, 4.0), opt_pos.?.y);

    const arr = coerceComponent([2]f32, .{ rx, 9 });
    try testing.expectEqual(@as(f32, 3.0), arr[0]);
    try testing.expectEqual(@as(f32, 9.0), arr[1]);

    const avec = coerceComponent(AlignedVec, .{ .v = .{ rx, 2, 3, 4 } });
    try testing.expectEqual(@as(f32, 3.0), avec.v[0]);
    try testing.expectEqual(@as(f32, 4.0), avec.v[3]);

    const u_val = coerceComponent(Payload, .{ .pos = .{ .x = rx, .y = 8 } });
    try testing.expectEqual(@as(f32, 3.0), u_val.pos.x);
    try testing.expectEqual(@as(f32, 8.0), u_val.pos.y);

    const tag = coerceComponent(ActiveTag, .{});
    try testing.expectEqual(ActiveTag{}, tag);
    try testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(tag)));
}
