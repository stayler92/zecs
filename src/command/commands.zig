const std = @import("std");
const constants = @import("../entity/constants.zig");
const EntityRef = constants.EntityRef;
const EntityReserver = @import("../entity/reserver.zig").EntityReserver;
const StoreKind = @import("../store/store_kind.zig").StoreKind;
const bundle_mod = @import("../shared/bundle.zig");
const log = @import("../log.zig");

pub const OpKind = enum(u8) {
    destroy,
    add,
    remove,
};

pub const Op = struct {
    kind: OpKind,
    field_idx: u16,
    entity: EntityRef,
    payload_offset: u32,
};

/// Returns an error message if `SubsetStores` is not a valid struct of stores, else `null`.
pub fn validateSubsetStoresMessage(comptime SubsetStores: type) ?[]const u8 {
    const info = @typeInfo(SubsetStores);
    if (info != .@"struct" or info.@"struct".is_tuple) {
        return "Commands expects a non-tuple Stores struct (or Empty)";
    }
    if (info.@"struct".field_names.len > std.math.maxInt(u16)) {
        return "Commands supports at most 65535 store fields";
    }
    inline for (info.@"struct".field_names, info.@"struct".field_types) |fname, FType| {
        const valid = switch (@typeInfo(FType)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(FType, "store_kind") and @TypeOf(FType.store_kind) == StoreKind and @hasDecl(FType, "Elem"),
            else => false,
        };
        if (!valid) {
            return "Commands SubsetStores field '" ++ fname ++ "' must be a SparseSet(T) or Singleton(T)";
        }
    }
    return null;
}

/// Returns an error message if `SubsetStores` is incompatible with `WorldStores`
/// (missing entity-store field or mismatched `Elem` type), else `null`.
pub fn validateFlushCompatibilityMessage(comptime WorldStores: type, comptime SubsetStores: type) ?[]const u8 {
    const sub_info = @typeInfo(SubsetStores).@"struct";
    inline for (sub_info.field_names, sub_info.field_types) |fname, SubType| {
        if (comptime SubType.store_kind == StoreKind.entity_store) {
            if (!@hasField(WorldStores, fname)) {
                return "World.flushCommands: target World is missing entity store field '" ++ fname ++ "' declared in Commands";
            }
            const WorldFieldType = @FieldType(WorldStores, fname);
            if (!@hasDecl(WorldFieldType, "store_kind") or WorldFieldType.store_kind != StoreKind.entity_store) {
                return "World.flushCommands: target World field '" ++ fname ++ "' is not an entity store";
            }
            if (WorldFieldType.Elem != SubType.Elem) {
                return "World.flushCommands: store field '" ++ fname ++ "' Elem mismatch (" ++ @typeName(WorldFieldType.Elem) ++ " vs " ++ @typeName(SubType.Elem) ++ ")";
            }
        }
    }
    return null;
}

pub fn validateFlushCompatibility(comptime WorldStores: type, comptime SubsetStores: type) void {
    if (comptime validateFlushCompatibilityMessage(WorldStores, SubsetStores)) |msg| {
        @compileError(msg);
    }
}

/// Subset-typed deferred structural command buffer.
///
/// Records `spawn`, `destroy`, `add`, and `remove` into two compact flat buffers
/// (`ops` + byte `payload`), keeping `@sizeOf(Commands(SubsetStores))` constant
/// regardless of how many stores or how large the component types are.
///
/// A `Commands(SimStores)` can be flushed into any superset `World` (e.g.
/// `ServerWorld`, `ClientWorld`, `TestWorld`) via `world.flushCommands(&cmds)`.
/// `Commands(Empty)` supports `spawn` and `destroy` against any `World`.
pub fn Commands(comptime SubsetStores: type) type {
    if (comptime validateSubsetStoresMessage(SubsetStores)) |msg| {
        @compileError(msg);
    }
    const sub_info = @typeInfo(SubsetStores).@"struct";

    return struct {
        const Self = @This();
        pub const is_commands = true;
        pub const StoresType = SubsetStores;

        ops: std.ArrayList(Op) = .empty,
        payload: std.ArrayList(u8) = .empty,
        allocator: ?std.mem.Allocator = null,
        reserver: ?*EntityReserver = null,

        pub const empty: Self = .{};

        pub fn init(allocator: std.mem.Allocator, reserver: ?*EntityReserver) Self {
            return .{
                .ops = .empty,
                .payload = .empty,
                .allocator = allocator,
                .reserver = reserver,
            };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.ops.deinit(allocator);
            self.payload.deinit(allocator);
        }

        /// Bind allocator and active `EntityReserver` (used by `Schedule` before
        /// running a stage, or directly by standalone callers).
        pub fn bind(self: *Self, allocator: std.mem.Allocator, reserver: *EntityReserver) void {
            self.allocator = allocator;
            self.reserver = reserver;
        }

        pub fn bindReserver(self: *Self, reserver: *EntityReserver) void {
            self.reserver = reserver;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            const prev_ops = self.ops.items.len;
            self.ops.clearRetainingCapacity();
            self.payload.clearRetainingCapacity();
            if (prev_ops > 0) {
                log.trace(.commands, "Commands.clearRetainingCapacity: cleared {d} ops", .{prev_ops});
            }
        }

        pub fn len(self: *const Self) usize {
            return self.ops.items.len;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.ops.items.len == 0;
        }

        /// Reserve a real `EntityRef` immediately via the bound lock-free `EntityReserver`.
        pub fn spawn(self: *Self) error{TooManyEntities}!EntityRef {
            const r = self.reserver orelse @panic("Commands.spawn called without a bound EntityReserver; call cmds.bindReserver(world.reserver())");
            const ref = try r.reserve();
            log.trace(.commands, "Commands.spawn: reserved id={d} gen={d}", .{ ref.id, ref.gen });
            return ref;
        }

        /// Reserve a real `EntityRef` immediately using an explicit `*EntityReserver`.
        pub fn spawnWith(self: *Self, reserver: *EntityReserver) error{TooManyEntities}!EntityRef {
            _ = self;
            const ref = try reserver.reserve();
            log.trace(.commands, "Commands.spawnWith: reserved id={d} gen={d}", .{ ref.id, ref.gen });
            return ref;
        }

        /// Enqueue entity destruction. Applied in emission order during `flushCommands`.
        pub fn destroy(self: *Self, ref: EntityRef) std.mem.Allocator.Error!void {
            const alloc = self.allocator orelse @panic("Commands.destroy called without a bound allocator");
            try self.ops.append(alloc, .{
                .kind = .destroy,
                .field_idx = 0,
                .entity = ref,
                .payload_offset = 0,
            });
            log.trace(.commands, "Commands.destroy: queued id={d} gen={d} (ops={d})", .{
                ref.id,
                ref.gen,
                self.ops.items.len,
            });
        }

        fn resolveFieldIndexByName(comptime name: []const u8) u16 {
            inline for (sub_info.field_names, sub_info.field_types, 0..) |fname, FType, idx| {
                if (comptime std.mem.eql(u8, fname, name)) {
                    if (comptime FType.store_kind != StoreKind.entity_store) {
                        @compileError("Commands: field '" ++ name ++ "' is a singleton, not an entity store");
                    }
                    return @intCast(idx);
                }
            }
            @compileError("Commands: unknown entity store field '" ++ name ++ "' in " ++ @typeName(SubsetStores));
        }

        fn resolveFieldIndex(comptime field: anytype) u16 {
            return resolveFieldIndexByName(@tagName(field));
        }

        fn FieldElem(comptime field: anytype) type {
            const idx = resolveFieldIndex(field);
            return sub_info.field_types[idx].Elem;
        }

        const BundleMetrics = struct {
            total_ops: usize,
            total_payload_bytes: usize,
        };

        fn validateAndMeasureBundle(comptime Bundle: type, comptime context: []const u8) BundleMetrics {
            bundle_mod.validateBundleStruct(Bundle, context);
            const b_info = @typeInfo(Bundle).@"struct";
            if (b_info.field_names.len == 0) {
                return .{
                    .total_ops = 0,
                    .total_payload_bytes = 0,
                };
            }
            comptime var total_bytes: usize = 0;
            inline for (b_info.field_names) |fname| {
                const idx = resolveFieldIndexByName(fname);
                const Elem = sub_info.field_types[idx].Elem;
                total_bytes += @sizeOf(Elem);
            }
            return .{
                .total_ops = b_info.field_names.len,
                .total_payload_bytes = total_bytes,
            };
        }

        fn appendBundleAssumeCapacity(self: *Self, ref: EntityRef, bundle: anytype) void {
            const b_info = @typeInfo(@TypeOf(bundle)).@"struct";
            inline for (b_info.field_names) |fname| {
                const field_idx = comptime resolveFieldIndexByName(fname);
                const Elem = comptime sub_info.field_types[field_idx].Elem;
                const size = @sizeOf(Elem);
                const value: Elem = bundle_mod.coerceComponent(Elem, @field(bundle, fname));

                const offset: u32 = if (comptime size > 0) @intCast(self.payload.items.len) else 0;
                if (comptime size > 0) {
                    self.payload.appendSliceAssumeCapacity(std.mem.asBytes(&value));
                }
                self.ops.appendAssumeCapacity(.{
                    .kind = .add,
                    .field_idx = field_idx,
                    .entity = ref,
                    .payload_offset = offset,
                });
                log.trace(.commands, "Commands.addBundle(.{s}): queued id={d} gen={d} ({d}B, ops={d})", .{
                    fname,
                    ref.id,
                    ref.gen,
                    size,
                    self.ops.items.len,
                });
            }
        }

        /// Enqueue a deferred component insert/overwrite for `ref`.
        /// Zero-sized components push zero payload bytes.
        /// OOM-safe: reserves both `ops` and `payload` capacity before mutating either.
        pub fn add(
            self: *Self,
            ref: EntityRef,
            comptime field: anytype,
            value: FieldElem(field),
        ) std.mem.Allocator.Error!void {
            const alloc = self.allocator orelse @panic("Commands.add called without a bound allocator");
            const field_idx = comptime resolveFieldIndex(field);
            const Elem = comptime FieldElem(field);
            const size = @sizeOf(Elem);

            try self.ops.ensureUnusedCapacity(alloc, 1);
            if (comptime size > 0) {
                try self.payload.ensureUnusedCapacity(alloc, size);
            }

            const offset: u32 = if (comptime size > 0) @intCast(self.payload.items.len) else 0;
            if (comptime size > 0) {
                self.payload.appendSliceAssumeCapacity(std.mem.asBytes(&value));
            }
            self.ops.appendAssumeCapacity(.{
                .kind = .add,
                .field_idx = field_idx,
                .entity = ref,
                .payload_offset = offset,
            });
            log.trace(.commands, "Commands.add(.{s}): queued id={d} gen={d} ({d}B, ops={d})", .{
                @tagName(field),
                ref.id,
                ref.gen,
                size,
                self.ops.items.len,
            });
        }

        /// Enqueue a deferred component removal for `ref`.
        pub fn remove(
            self: *Self,
            ref: EntityRef,
            comptime field: anytype,
        ) std.mem.Allocator.Error!void {
            const alloc = self.allocator orelse @panic("Commands.remove called without a bound allocator");
            const field_idx = comptime resolveFieldIndex(field);
            try self.ops.append(alloc, .{
                .kind = .remove,
                .field_idx = field_idx,
                .entity = ref,
                .payload_offset = 0,
            });
            log.trace(.commands, "Commands.remove(.{s}): queued id={d} gen={d} (ops={d})", .{
                @tagName(field),
                ref.id,
                ref.gen,
                self.ops.items.len,
            });
        }

        /// Enqueue deferred component inserts/overwrites for every field in `bundle`.
        /// Accepts `.{}` (no-op) or a struct literal with named fields matching entity
        /// stores in `SubsetStores`. Component values accept typed structs and runtime
        /// anonymous struct literals.
        ///
        /// Strong OOM atomicity: reserves capacity for all ops and payload bytes before
        /// mutating either buffer, so an `OutOfMemory` error leaves `Commands` untouched.
        pub fn addBundle(
            self: *Self,
            entity_ref: EntityRef,
            bundle: anytype,
        ) std.mem.Allocator.Error!void {
            const metrics = comptime validateAndMeasureBundle(@TypeOf(bundle), "Commands.addBundle");
            if (comptime metrics.total_ops == 0) return;

            const alloc = self.allocator orelse @panic("Commands.addBundle called without a bound allocator");
            try self.ops.ensureUnusedCapacity(alloc, metrics.total_ops);
            if (comptime metrics.total_payload_bytes > 0) {
                try self.payload.ensureUnusedCapacity(alloc, metrics.total_payload_bytes);
            }

            self.appendBundleAssumeCapacity(entity_ref, bundle);
        }

        /// Reserve a real `EntityRef` via the bound `EntityReserver` and enqueue deferred
        /// component inserts for every field in `bundle`.
        /// Accepts `.{}` (equivalent to `spawn()`) or a struct literal with named fields
        /// matching entity stores in `SubsetStores`.
        ///
        /// Strong OOM atomicity: reserves `ops` and `payload` capacity BEFORE reserving an
        /// entity ID, so an `OutOfMemory` error never consumes an ID from `EntityReserver`.
        pub fn spawnWithBundle(
            self: *Self,
            bundle: anytype,
        ) error{ TooManyEntities, OutOfMemory }!EntityRef {
            const metrics = comptime validateAndMeasureBundle(@TypeOf(bundle), "Commands.spawnWithBundle");
            if (comptime metrics.total_ops > 0) {
                const alloc = self.allocator orelse @panic("Commands.spawnWithBundle called without a bound allocator");
                try self.ops.ensureUnusedCapacity(alloc, metrics.total_ops);
                if (comptime metrics.total_payload_bytes > 0) {
                    try self.payload.ensureUnusedCapacity(alloc, metrics.total_payload_bytes);
                }
            }

            const entity_ref = try self.spawn();
            if (comptime metrics.total_ops > 0) {
                self.appendBundleAssumeCapacity(entity_ref, bundle);
            }
            return entity_ref;
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;
const Singleton = @import("../store/singleton.zig").Singleton;
const world_mod = @import("../world.zig");
const World = world_mod.World;
const Empty = world_mod.Empty;
const FullOwning = @import("../group/group.zig").FullOwning;
const MergeStructs = @import("../shared/merge_structs.zig").MergeStructs;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const AlignedVec = struct { v: @Vector(4, f32) align(16) };
const ActiveTag = struct {};

const SimStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    active: SparseSet(ActiveTag),
    aligned: SparseSet(AlignedVec),
};

const RenderStores = struct {
    tint: SparseSet(u32),
    frame_counter: Singleton(struct { n: u32 = 0 }),
};

const ClientStores = MergeStructs(.{ SimStores, RenderStores });

const MoverGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
};

const ClientWorld = World(.{ .stores = ClientStores, .groups = MoverGroups });

test "Commands - constant struct footprint independent of SubsetStores" {
    try testing.expectEqual(@sizeOf(Commands(Empty)), @sizeOf(Commands(SimStores)));
    try testing.expectEqual(@sizeOf(Commands(Empty)), @sizeOf(Commands(ClientStores)));
}

test "Commands - validateFlushCompatibilityMessage catches missing and mismatched fields" {
    const MissingStores = struct {
        pos: SparseSet(Pos),
        nonexistent: SparseSet(u32),
    };
    const msg_missing = comptime validateFlushCompatibilityMessage(ClientStores, MissingStores);
    try testing.expect(msg_missing != null);
    try testing.expect(std.mem.indexOf(u8, msg_missing.?, "nonexistent") != null);

    const MismatchStores = struct {
        pos: SparseSet(i32), // wrong Elem type
    };
    const msg_mismatch = comptime validateFlushCompatibilityMessage(ClientStores, MismatchStores);
    try testing.expect(msg_mismatch != null);
    try testing.expect(std.mem.indexOf(u8, msg_mismatch.?, "pos") != null);

    try testing.expect(comptime validateFlushCompatibilityMessage(ClientStores, SimStores) == null);
    try testing.expect(comptime validateFlushCompatibilityMessage(ClientStores, Empty) == null);
}

test "Commands - SimStores flushes into superset ClientWorld, packs groups, handles ZST & align(16)" {
    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    const doomed = try world.createEntity();
    try world.addComponent(doomed, .pos, .{ .x = 9, .y = 9 });
    try world.addComponent(doomed, .vel, .{ .dx = 1, .dy = 1 });

    var cmds = Commands(SimStores).init(testing.allocator, world.reserver());
    defer cmds.deinit(testing.allocator);

    const spawned = try cmds.spawn();
    try cmds.add(spawned, .pos, .{ .x = 1, .y = 2 });
    try cmds.add(spawned, .vel, .{ .dx = 3, .dy = 4 });
    try cmds.add(spawned, .active, .{});
    try cmds.add(spawned, .aligned, .{ .v = .{ 1, 2, 3, 4 } });
    try cmds.destroy(doomed);

    // ZST active added zero bytes beyond Pos + Vel + AlignedVec
    try testing.expectEqual(@sizeOf(Pos) + @sizeOf(Vel) + @sizeOf(AlignedVec), cmds.payload.items.len);

    try world.flushCommands(&cmds);

    try testing.expect(cmds.isEmpty());
    try testing.expect(cmds.ops.capacity > 0);
    try testing.expect(world.isAlive(spawned));
    try testing.expect(!world.isAlive(doomed));

    try testing.expectEqual(@as(f32, 1), world.getComponent(spawned, .pos).?.x);
    try testing.expectEqual(@as(f32, 4), world.getComponent(spawned, .vel).?.dy);
    try testing.expect(world.getComponent(spawned, .active) != null);
    try testing.expectEqual(@as(f32, 3), world.getComponent(spawned, .aligned).?.v[2]);

    // Group packed on flush, doomed unpacked on destroy
    const g = world.groupView(.movers).groupSlice();
    try testing.expectEqual(@as(usize, 1), g.entities.len);
    try testing.expectEqual(spawned.id, g.entities[0]);
}

test "Commands(Empty) - spawn and destroy on any World" {
    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    const existing = try world.createEntity();

    var cmds = Commands(Empty).init(testing.allocator, world.reserver());
    defer cmds.deinit(testing.allocator);

    const fresh = try cmds.spawn();
    try cmds.destroy(existing);

    try world.flushCommands(&cmds);
    try testing.expect(world.isAlive(fresh));
    try testing.expect(!world.isAlive(existing));
}

test "Commands - preserves exact emission order and safely skips stale targets" {
    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    const doomed = try world.createEntity();

    var cmds = Commands(SimStores).init(testing.allocator, world.reserver());
    defer cmds.deinit(testing.allocator);

    // add v1 -> remove -> add v2
    try cmds.add(e, .pos, .{ .x = 1, .y = 1 });
    try cmds.remove(e, .pos);
    try cmds.add(e, .pos, .{ .x = 42, .y = 99 });

    // destroy doomed, then try add & remove targeting doomed -> must safely skip
    try cmds.destroy(doomed);
    try cmds.add(doomed, .pos, .{ .x = 7, .y = 7 });
    try cmds.remove(doomed, .pos);

    try world.flushCommands(&cmds);

    try testing.expectEqual(@as(f32, 42), world.getComponent(e, .pos).?.x);
    try testing.expectEqual(@as(f32, 99), world.getComponent(e, .pos).?.y);
    try testing.expect(!world.isAlive(doomed));
    try testing.expect(!world.stores.pos.contains(doomed.id));
}

test "Commands - repeated flushes retain capacity with zero leaks" {
    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    var cmds = Commands(SimStores).init(testing.allocator, null);
    defer cmds.deinit(testing.allocator);

    var cap_after_first: usize = 0;
    for (0..5) |round| {
        cmds.bindReserver(world.reserver());
        const e = try cmds.spawn();
        try cmds.add(e, .pos, .{ .x = @floatFromInt(round), .y = 0 });
        try world.flushCommands(&cmds);
        if (round == 0) {
            cap_after_first = cmds.ops.capacity;
            try testing.expect(cap_after_first > 0);
        } else {
            try testing.expectEqual(cap_after_first, cmds.ops.capacity);
        }
    }
    try testing.expectEqual(@as(usize, 5), world.stores.pos.count());
}

test "Commands - addBundle and spawnWithBundle support typed, runtime anonymous literals, ZSTs, align(16), and group packing" {
    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    const existing = try world.createEntity();

    var cmds = Commands(SimStores).init(testing.allocator, world.reserver());
    defer cmds.deinit(testing.allocator);

    var rx: f32 = 10.0;
    rx += 0.5;
    var ry: f32 = 20.0;
    ry += 0.25;

    try cmds.addBundle(existing, .{
        .pos = .{ .x = rx, .y = ry },
        .vel = Vel{ .dx = 1, .dy = 2 },
        .active = .{},
    });

    const spawned = try cmds.spawnWithBundle(.{
        .pos = Pos{ .x = 3, .y = 4 },
        .vel = .{ .dx = rx, .dy = -1 },
        .active = .{},
        .aligned = .{ .v = .{ rx, 2, 3, 4 } },
    });

    // ZST active contributes zero payload bytes
    const expected_payload = (@sizeOf(Pos) + @sizeOf(Vel)) * 2 + @sizeOf(AlignedVec);
    try testing.expectEqual(expected_payload, cmds.payload.items.len);
    try testing.expectEqual(@as(usize, 7), cmds.len());

    try world.flushCommands(&cmds);
    try testing.expect(cmds.isEmpty());

    try testing.expectEqual(@as(f32, 10.5), world.getComponent(existing, .pos).?.x);
    try testing.expectEqual(@as(f32, 20.25), world.getComponent(existing, .pos).?.y);
    try testing.expectEqual(@as(f32, 1), world.getComponent(existing, .vel).?.dx);
    try testing.expect(world.getComponent(existing, .active) != null);

    try testing.expect(world.isAlive(spawned));
    try testing.expectEqual(@as(f32, 3), world.getComponent(spawned, .pos).?.x);
    try testing.expectEqual(@as(f32, 10.5), world.getComponent(spawned, .vel).?.dx);
    try testing.expectEqual(@as(f32, -1), world.getComponent(spawned, .vel).?.dy);
    try testing.expect(world.getComponent(spawned, .active) != null);
    try testing.expectEqual(@as(f32, 10.5), world.getComponent(spawned, .aligned).?.v[0]);
    try testing.expectEqual(@as(f32, 4), world.getComponent(spawned, .aligned).?.v[3]);

    // Both entities packed cleanly into FullOwning(.{ .pos, .vel })
    try testing.expectEqual(@as(usize, 2), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
}

test "Commands - empty bundle .{} works with addBundle and spawnWithBundle including Commands(Empty)" {
    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    // Commands(SimStores) with empty bundle
    {
        var cmds = Commands(SimStores).init(testing.allocator, world.reserver());
        defer cmds.deinit(testing.allocator);

        const e = try cmds.spawnWithBundle(.{});
        try cmds.addBundle(e, .{});
        try testing.expect(cmds.isEmpty());
        try testing.expectEqual(@as(usize, 0), cmds.payload.items.len);

        try world.flushCommands(&cmds);
        try testing.expect(world.isAlive(e));
        try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    }

    // Commands(Empty) with empty bundle
    {
        var cmds = Commands(Empty).init(testing.allocator, world.reserver());
        defer cmds.deinit(testing.allocator);

        const e = try cmds.spawnWithBundle(.{});
        try cmds.addBundle(e, .{});
        try testing.expect(cmds.isEmpty());

        try world.flushCommands(&cmds);
        try testing.expect(world.isAlive(e));
    }
}

test "Commands - addBundle and spawnWithBundle preserve strong OOM atomicity without consuming entity IDs" {
    // addBundle OOM leaves ops and payload completely untouched (both ops OOM and payload OOM)
    {
        var world = ClientWorld.init(testing.allocator);
        defer world.deinit();
        const e = try world.createEntity();

        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var cmds = Commands(SimStores).init(failing.allocator(), world.reserver());
        defer cmds.deinit(failing.allocator());

        // Fail on ops allocation (alloc #0)
        failing.fail_index = failing.alloc_index;
        try testing.expectError(error.OutOfMemory, cmds.addBundle(e, .{
            .pos = .{ .x = 1, .y = 2 },
            .vel = .{ .dx = 3, .dy = 4 },
        }));
        try testing.expectEqual(@as(usize, 0), cmds.ops.items.len);
        try testing.expectEqual(@as(usize, 0), cmds.payload.items.len);

        // Allow ops allocation to succeed, fail on payload allocation (alloc #1)
        failing.fail_index = failing.alloc_index + 1;
        try testing.expectError(error.OutOfMemory, cmds.addBundle(e, .{
            .pos = .{ .x = 1, .y = 2 },
            .vel = .{ .dx = 3, .dy = 4 },
        }));
        try testing.expectEqual(@as(usize, 0), cmds.ops.items.len);
        try testing.expectEqual(@as(usize, 0), cmds.payload.items.len);

        // Subsequent call with working allocator succeeds cleanly
        failing.fail_index = std.math.maxInt(usize);
        try cmds.addBundle(e, .{
            .pos = .{ .x = 1, .y = 2 },
            .vel = .{ .dx = 3, .dy = 4 },
        });
        try testing.expectEqual(@as(usize, 2), cmds.ops.items.len);
        try testing.expectEqual(@sizeOf(Pos) + @sizeOf(Vel), cmds.payload.items.len);
        try world.flushCommands(&cmds);
        try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    }

    // spawnWithBundle OOM does NOT consume a reserved entity ID from EntityReserver
    {
        var world = ClientWorld.init(testing.allocator);
        defer world.deinit();

        const e0 = try world.createEntity();
        try world.destroyEntity(e0); // recycled = [0] (next gen = 2)

        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var cmds = Commands(SimStores).init(failing.allocator(), world.reserver());
        defer cmds.deinit(failing.allocator());

        // Fail on ops allocation (alloc #0)
        failing.fail_index = failing.alloc_index;
        try testing.expectError(error.OutOfMemory, cmds.spawnWithBundle(.{
            .pos = .{ .x = 1, .y = 2 },
            .vel = .{ .dx = 3, .dy = 4 },
        }));
        try testing.expectEqual(@as(usize, 0), cmds.ops.items.len);
        try testing.expectEqual(@as(usize, 0), cmds.payload.items.len);

        // Allow ops allocation to succeed, fail on payload allocation (alloc #1)
        failing.fail_index = failing.alloc_index + 1;
        try testing.expectError(error.OutOfMemory, cmds.spawnWithBundle(.{
            .pos = .{ .x = 1, .y = 2 },
            .vel = .{ .dx = 3, .dy = 4 },
        }));
        try testing.expectEqual(@as(usize, 0), cmds.ops.items.len);
        try testing.expectEqual(@as(usize, 0), cmds.payload.items.len);

        // Next spawn() must still receive the untouched recycled slot (id=0, gen=2)
        failing.fail_index = std.math.maxInt(usize);
        const reserved = try cmds.spawn();
        try testing.expectEqual(e0.id, reserved.id);
        try testing.expectEqual(@as(constants.GenerationType, 2), reserved.gen);

        try world.flushCommands(&cmds);
        try testing.expect(world.isAlive(reserved));
    }
}
