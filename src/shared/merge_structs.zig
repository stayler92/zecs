const std = @import("std");

const FieldAttrs = @typeInfo(@FieldType(std.builtin.Type.Struct, "field_attrs")).pointer.child;

/// Returns a human-readable error message if `struct_types` cannot be merged
/// (non-tuple input, non-struct element, or duplicate field name), else `null`.
pub fn validateMergeMessage(comptime struct_types: anytype) ?[]const u8 {
    const tuple_info = @typeInfo(@TypeOf(struct_types));
    if (tuple_info != .@"struct" or !tuple_info.@"struct".is_tuple) {
        return "MergeStructs expects a tuple of struct types, e.g. .{ SimStores, RenderStores }";
    }

    const tuple_fields = tuple_info.@"struct".field_names;
    comptime var total: usize = 0;
    inline for (tuple_fields) |tf| {
        const S = @field(struct_types, tf);
        if (@TypeOf(S) != type) {
            return "MergeStructs tuple elements must be types";
        }
        const s_info = @typeInfo(S);
        if (s_info != .@"struct" or s_info.@"struct".is_tuple) {
            return "MergeStructs expects non-tuple struct types, got " ++ @typeName(S);
        }
        total += s_info.@"struct".field_names.len;
    }

    var seen: [total][]const u8 = undefined;
    var count: usize = 0;
    inline for (tuple_fields) |tf| {
        const S = @field(struct_types, tf);
        const s_info = @typeInfo(S).@"struct";
        inline for (s_info.field_names) |fname| {
            for (seen[0..count]) |existing| {
                if (std.mem.eql(u8, existing, fname)) {
                    return "MergeStructs: duplicate field name '" ++ fname ++ "'";
                }
            }
            seen[count] = fname;
            count += 1;
        }
    }

    return null;
}

/// Comptime struct composition helper. Produces a new struct type containing
/// the union of all fields from the input struct types in declaration order,
/// preserving field types, alignments, and default values.
///
/// Fails compilation if any two input structs declare a field with the same name.
pub fn MergeStructs(comptime struct_types: anytype) type {
    if (comptime validateMergeMessage(struct_types)) |msg| {
        @compileError(msg);
    }

    const tuple_fields = @typeInfo(@TypeOf(struct_types)).@"struct".field_names;
    comptime var total: usize = 0;
    inline for (tuple_fields) |tf| {
        const S = @field(struct_types, tf);
        total += @typeInfo(S).@"struct".field_names.len;
    }

    if (total == 0) return struct {};

    var names: [total][]const u8 = undefined;
    var types: [total]type = undefined;
    var attrs: [total]FieldAttrs = undefined;

    comptime var idx: usize = 0;
    inline for (tuple_fields) |tf| {
        const S = @field(struct_types, tf);
        const s_info = @typeInfo(S).@"struct";
        inline for (s_info.field_names, s_info.field_types, s_info.field_attrs) |fname, FType, fattr| {
            names[idx] = fname;
            types[idx] = FType;
            attrs[idx] = fattr;
            idx += 1;
        }
    }

    return @Struct(.auto, null, &names, &types, &attrs);
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

test "MergeStructs - merges disjoint structs preserving field order and types" {
    const A = struct { x: i32, y: f32 };
    const B = struct { flag: bool };
    const Merged = MergeStructs(.{ A, B });

    const info = @typeInfo(Merged).@"struct";
    try testing.expectEqual(@as(usize, 3), info.field_names.len);
    try testing.expectEqualStrings("x", info.field_names[0]);
    try testing.expectEqualStrings("y", info.field_names[1]);
    try testing.expectEqualStrings("flag", info.field_names[2]);

    const val: Merged = .{ .x = 10, .y = 2.5, .flag = true };
    try testing.expectEqual(@as(i32, 10), val.x);
    try testing.expectEqual(@as(f32, 2.5), val.y);
    try testing.expect(val.flag);
}

test "MergeStructs - preserves default values and alignments" {
    const A = struct { a: u32 = 42, aligned: u64 align(16) = 7 };
    const B = struct { b: []const u8 = "ok" };
    const Merged = MergeStructs(.{ A, B });

    const val: Merged = .{};
    try testing.expectEqual(@as(u32, 42), val.a);
    try testing.expectEqual(@as(u64, 7), val.aligned);
    try testing.expectEqualStrings("ok", val.b);
    try testing.expectEqual(@as(usize, 16), @alignOf(Merged));
    try testing.expectEqual(@as(?usize, 16), @typeInfo(Merged).@"struct".field_attrs[1].@"align");
}

test "MergeStructs - handles empty structs and empty tuple" {
    const EmptyA = struct {};
    const NonEmpty = struct { count: usize = 3 };

    const M0 = MergeStructs(.{});
    try testing.expectEqual(@as(usize, 0), @typeInfo(M0).@"struct".field_names.len);

    const M1 = MergeStructs(.{ EmptyA, NonEmpty, EmptyA });
    const v: M1 = .{};
    try testing.expectEqual(@as(usize, 3), v.count);
}

test "MergeStructs - rejects duplicate field names with diagnostic" {
    const A = struct { pos: i32, vel: i32 };
    const B = struct { pos: f32, sprite: u8 };
    const msg = comptime validateMergeMessage(.{ A, B });
    try testing.expect(msg != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "duplicate") != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "pos") != null);
}
