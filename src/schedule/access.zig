//! Compiler-enforced typed system parameter views for `Schedule`.
//!
//! Every access view is a standalone concrete comptime-generated struct carrying
//! a `zecs_access_kind` marker, completely decoupled from any specific `World`
//! type so systems compile once and reuse across `ServerWorld`, `ClientWorld`,
//! and `TestWorld`.
//!
//! Safety boundaries enforced at compile time:
//! - `Read(T)` / `ReadField(.tag, T)`: read-only view over `SparseSet(T)`.
//! - `Write(T)` / `WriteField(.tag, T)`: value-mutable view over `SparseSet(T)`
//!   that intentionally omits structural mutation methods (`insert`, `remove`,
//!   `swapDense`, `clearRetainingCapacity`, `clearAndFree`).
//! - `ReadSingleton(T)` / `WriteSingleton(T)` (and `*Field` variants): typed
//!   views over `Singleton(T)`.
//! - `EventReader(T)` / `EventWriter(T)`: read-only access to `World`'s
//!   `Singleton(EventQueue(T))` and parallel-safe write access to a per-system
//!   staging buffer merged at the stage sync point.
const std = @import("std");
const builtin = @import("builtin");
const constants = @import("../entity/constants.zig");
const EntityIdType = constants.EntityIdType;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;
const Singleton = @import("../store/singleton.zig").Singleton;
const StoreKind = @import("../store/store_kind.zig").StoreKind;
const EventQueue = @import("../event/event_queue.zig").EventQueue;
const group_mod = @import("../group/group.zig");

const track_mutations = builtin.mode.runtimeSafety();

/// Execution thread preference for a scheduled system.
pub const ThreadAffinity = enum {
    /// May execute on any worker thread or the calling thread (default).
    any_thread,
    /// Must execute exclusively on the thread that invoked `runMultiThreaded`.
    main_thread,
};

/// Comptime identity tag carried by every zecs system access descriptor.
pub const AccessKind = enum {
    read_store,
    write_store,
    read_singleton,
    write_singleton,
    query,
    group,
    event_reader,
    event_writer,
};

/// Result of comptime store resolution against a `World`'s `Stores` struct.
pub const ResolveResult = union(enum) {
    ok: usize,
    err: []const u8,
};

/// Extract a comptime field/group tag name from an enum literal (e.g. `.pos`).
pub fn extractTagName(comptime tag: anytype) []const u8 {
    if (@typeInfo(@TypeOf(tag)) != .enum_literal) {
        @compileError("Expected an enum literal tag (e.g. .pos), got " ++ @typeName(@TypeOf(tag)));
    }
    return @tagName(tag);
}

/// Returns true if `T` is a container declaring `zecs_access_kind: AccessKind`.
pub fn isAccessDescriptor(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return false,
    }
    if (!@hasDecl(T, "zecs_access_kind")) return false;
    return @TypeOf(T.zecs_access_kind) == AccessKind;
}

// ---------------------------------------------------------------------------
// Entity store views: Read, Write, ReadField, WriteField
// ---------------------------------------------------------------------------

fn StoreView(comptime kind: AccessKind, comptime maybe_tag: ?[]const u8, comptime T: type) type {
    comptime {
        std.debug.assert(kind == .read_store or kind == .write_store);
    }
    if (kind == .read_store) {
        return struct {
            const Self = @This();
            pub const zecs_access_kind: AccessKind = .read_store;
            pub const Elem = T;
            pub const field_tag: ?[]const u8 = maybe_tag;
            pub const is_write = false;

            store: *const SparseSet(T),

            pub fn init(store: *const SparseSet(T)) Self {
                return .{ .store = store };
            }

            pub fn get(self: Self, entity_id: EntityIdType) ?*const T {
                return self.store.get(entity_id);
            }

            pub fn values(self: Self) []const T {
                return self.store.values();
            }

            pub fn entities(self: Self) []const EntityIdType {
                return self.store.entities();
            }

            pub fn contains(self: Self, entity_id: EntityIdType) bool {
                return self.store.contains(entity_id);
            }

            pub fn count(self: Self) usize {
                return self.store.count();
            }

            pub fn indexOf(self: Self, entity_id: EntityIdType) ?usize {
                return self.store.indexOf(entity_id);
            }
        };
    } else {
        return struct {
            const Self = @This();
            pub const zecs_access_kind: AccessKind = .write_store;
            pub const Elem = T;
            pub const field_tag: ?[]const u8 = maybe_tag;
            pub const is_write = true;

            store: *SparseSet(T),

            pub fn init(store: *SparseSet(T)) Self {
                return .{ .store = store };
            }

            pub fn get(self: Self, entity_id: EntityIdType) ?*const T {
                return self.store.get(entity_id);
            }

            pub fn getMut(self: Self, entity_id: EntityIdType) ?*T {
                return self.store.getMut(entity_id);
            }

            pub fn values(self: Self) []const T {
                return self.store.values();
            }

            pub fn valuesMut(self: Self) []T {
                return self.store.valuesMut();
            }

            pub fn entities(self: Self) []const EntityIdType {
                return self.store.entities();
            }

            pub fn contains(self: Self, entity_id: EntityIdType) bool {
                return self.store.contains(entity_id);
            }

            pub fn count(self: Self) usize {
                return self.store.count();
            }

            pub fn indexOf(self: Self, entity_id: EntityIdType) ?usize {
                return self.store.indexOf(entity_id);
            }
        };
    }
}

/// Read-only system parameter view over a `SparseSet(T)` store resolved by type `T`.
pub fn Read(comptime T: type) type {
    return StoreView(.read_store, null, T);
}

/// Value-mutable system parameter view over a `SparseSet(T)` store resolved by type `T`.
/// Intentionally omits structural operations (`insert`, `remove`, `clearRetainingCapacity`, `clearAndFree`).
pub fn Write(comptime T: type) type {
    return StoreView(.write_store, null, T);
}

/// Read-only system parameter view over a specific named `SparseSet(T)` field (disambiguates duplicate types).
pub fn ReadField(comptime field: anytype, comptime T: type) type {
    return StoreView(.read_store, extractTagName(field), T);
}

/// Value-mutable system parameter view over a specific named `SparseSet(T)` field (disambiguates duplicate types).
/// Intentionally omits structural operations (`insert`, `remove`, `clearRetainingCapacity`, `clearAndFree`).
pub fn WriteField(comptime field: anytype, comptime T: type) type {
    return StoreView(.write_store, extractTagName(field), T);
}

// ---------------------------------------------------------------------------
// Singleton views: ReadSingleton, WriteSingleton, ReadSingletonField, WriteSingletonField
// ---------------------------------------------------------------------------

fn SingletonView(comptime kind: AccessKind, comptime maybe_tag: ?[]const u8, comptime T: type) type {
    comptime {
        std.debug.assert(kind == .read_singleton or kind == .write_singleton);
    }
    if (kind == .read_singleton) {
        return struct {
            const Self = @This();
            pub const zecs_access_kind: AccessKind = .read_singleton;
            pub const Elem = T;
            pub const field_tag: ?[]const u8 = maybe_tag;
            pub const is_write = false;

            store: *const Singleton(T),

            pub fn init(store: *const Singleton(T)) Self {
                return .{ .store = store };
            }

            pub fn get(self: Self) *const T {
                return self.store.get();
            }
        };
    } else {
        return struct {
            const Self = @This();
            pub const zecs_access_kind: AccessKind = .write_singleton;
            pub const Elem = T;
            pub const field_tag: ?[]const u8 = maybe_tag;
            pub const is_write = true;

            store: *Singleton(T),

            pub fn init(store: *Singleton(T)) Self {
                return .{ .store = store };
            }

            pub fn get(self: Self) *const T {
                return self.store.get();
            }

            pub fn getMut(self: Self) *T {
                return self.store.getMut();
            }

            pub fn set(self: Self, value: T) void {
                self.store.set(value);
            }
        };
    }
}

/// Read-only system parameter view over a `Singleton(T)` store resolved by type `T`.
pub fn ReadSingleton(comptime T: type) type {
    return SingletonView(.read_singleton, null, T);
}

/// Mutable system parameter view over a `Singleton(T)` store resolved by type `T`.
pub fn WriteSingleton(comptime T: type) type {
    return SingletonView(.write_singleton, null, T);
}

/// Read-only system parameter view over a specific named `Singleton(T)` field.
pub fn ReadSingletonField(comptime field: anytype, comptime T: type) type {
    return SingletonView(.read_singleton, extractTagName(field), T);
}

/// Mutable system parameter view over a specific named `Singleton(T)` field.
pub fn WriteSingletonField(comptime field: anytype, comptime T: type) type {
    return SingletonView(.write_singleton, extractTagName(field), T);
}

// ---------------------------------------------------------------------------
// Event views: EventReader(T), EventWriter(T)
// ---------------------------------------------------------------------------

/// Read-only system parameter view over a `World` `Singleton(EventQueue(T))`.
pub fn EventReader(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const zecs_access_kind: AccessKind = .event_reader;
        pub const Elem = T;
        pub const is_write = false;

        queue: *const EventQueue(T),

        pub fn init(queue: *const EventQueue(T)) Self {
            return .{ .queue = queue };
        }

        pub fn items(self: Self) []const T {
            return self.queue.items();
        }

        pub fn len(self: Self) usize {
            return self.queue.len();
        }

        pub fn isEmpty(self: Self) bool {
            return self.queue.isEmpty();
        }
    };
}

/// Parallel-safe system parameter view that appends events into a per-system
/// staging `EventQueue(T)` merged into `World`'s `Singleton(EventQueue(T))`
/// in declaration order at the stage sync point.
pub fn EventWriter(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const zecs_access_kind: AccessKind = .event_writer;
        pub const Elem = T;
        pub const is_write = false;

        queue: *EventQueue(T),
        allocator: std.mem.Allocator,

        pub fn init(queue: *EventQueue(T), allocator: std.mem.Allocator) Self {
            return .{
                .queue = queue,
                .allocator = allocator,
            };
        }

        pub fn push(self: Self, value: T) std.mem.Allocator.Error!void {
            try self.queue.push(self.allocator, value);
        }

        pub fn appendSlice(self: Self, slice: []const T) std.mem.Allocator.Error!void {
            try self.queue.appendSlice(self.allocator, slice);
        }

        pub fn len(self: Self) usize {
            return self.queue.len();
        }

        pub fn isEmpty(self: Self) bool {
            return self.queue.isEmpty();
        }
    };
}

// ---------------------------------------------------------------------------
// Comptime store resolution helpers
// ---------------------------------------------------------------------------

/// Resolve an entity store (`SparseSet(Elem)`) field index on `Stores`.
pub fn resolveEntityStore(
    comptime Stores: type,
    comptime maybe_tag: ?[]const u8,
    comptime Elem: type,
) ResolveResult {
    const info = @typeInfo(Stores).@"struct";
    if (maybe_tag) |tag| {
        for (info.field_names, info.field_types, 0..) |fname, FType, idx| {
            if (std.mem.eql(u8, fname, tag)) {
                if (FType.store_kind != StoreKind.entity_store) {
                    return .{ .err = "Stores field '" ++ tag ++ "' is a Singleton, not a SparseSet(" ++ @typeName(Elem) ++ ")" };
                }
                if (FType.Elem != Elem) {
                    return .{ .err = "Stores field '" ++ tag ++ "' has Elem " ++ @typeName(FType.Elem) ++ ", expected " ++ @typeName(Elem) };
                }
                return .{ .ok = idx };
            }
        }
        return .{ .err = "Unknown entity store field '" ++ tag ++ "' in " ++ @typeName(Stores) };
    }

    var match_idx: ?usize = null;
    for (info.field_types, 0..) |FType, idx| {
        if (FType.store_kind == StoreKind.entity_store and FType.Elem == Elem) {
            if (match_idx != null) {
                return .{ .err = "Ambiguous component " ++ @typeName(Elem) ++ ": multiple SparseSet fields share this type; use ReadField/WriteField" };
            }
            match_idx = idx;
        }
    }
    if (match_idx) |idx| return .{ .ok = idx };
    return .{ .err = "Component " ++ @typeName(Elem) ++ " is not registered as a SparseSet in " ++ @typeName(Stores) };
}

/// Resolve a singleton store (`Singleton(Elem)`) field index on `Stores`.
pub fn resolveSingletonStore(
    comptime Stores: type,
    comptime maybe_tag: ?[]const u8,
    comptime Elem: type,
) ResolveResult {
    const info = @typeInfo(Stores).@"struct";
    if (maybe_tag) |tag| {
        for (info.field_names, info.field_types, 0..) |fname, FType, idx| {
            if (std.mem.eql(u8, fname, tag)) {
                if (FType.store_kind != StoreKind.singleton) {
                    return .{ .err = "Stores field '" ++ tag ++ "' is a SparseSet, not a Singleton(" ++ @typeName(Elem) ++ ")" };
                }
                if (FType.Elem != Elem) {
                    return .{ .err = "Stores field '" ++ tag ++ "' has Elem " ++ @typeName(FType.Elem) ++ ", expected " ++ @typeName(Elem) };
                }
                return .{ .ok = idx };
            }
        }
        return .{ .err = "Unknown singleton store field '" ++ tag ++ "' in " ++ @typeName(Stores) };
    }

    var match_idx: ?usize = null;
    for (info.field_types, 0..) |FType, idx| {
        if (FType.store_kind == StoreKind.singleton and FType.Elem == Elem) {
            if (match_idx != null) {
                return .{ .err = "Ambiguous singleton " ++ @typeName(Elem) ++ ": multiple Singleton fields share this type; use ReadSingletonField/WriteSingletonField" };
            }
            match_idx = idx;
        }
    }
    if (match_idx) |idx| return .{ .ok = idx };
    return .{ .err = "Singleton " ++ @typeName(Elem) ++ " is not registered in " ++ @typeName(Stores) };
}

/// Resolve a `Singleton(EventQueue(EventType))` field index on `Stores`.
pub fn resolveEventQueueStore(
    comptime Stores: type,
    comptime EventType: type,
) ResolveResult {
    return resolveSingletonStore(Stores, null, EventQueue(EventType));
}

// ---------------------------------------------------------------------------
// Query & QueryExclude concrete system views
// ---------------------------------------------------------------------------

fn normalizeIncludeDescriptors(comptime AccessTuple: anytype) []const type {
    const T = @TypeOf(AccessTuple);
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .slice and info.pointer.child == type) {
        if (AccessTuple.len == 0) @compileError("Query requires at least one Read/Write access descriptor");
        for (AccessTuple) |D| {
            validateQueryIncludeDescriptor(D);
        }
        return AccessTuple;
    }
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("Query expects a tuple of Read(T)/Write(T)/ReadField/WriteField descriptors, e.g. .{ ecs.Write(Pos), ecs.Read(Vel) }");
    }
    const fnames = info.@"struct".field_names;
    if (fnames.len == 0) {
        @compileError("Query requires at least one Read/Write access descriptor");
    }
    var out: [fnames.len]type = undefined;
    inline for (fnames, 0..) |fname, i| {
        const val = @field(AccessTuple, fname);
        if (@TypeOf(val) != type) {
            @compileError("Query tuple elements must be Read/Write descriptor types");
        }
        validateQueryIncludeDescriptor(val);
        out[i] = val;
    }
    const frozen = out;
    return &frozen;
}

fn validateQueryIncludeDescriptor(comptime D: type) void {
    if (!isAccessDescriptor(D) or (D.zecs_access_kind != .read_store and D.zecs_access_kind != .write_store)) {
        @compileError("Query include descriptor '" ++ @typeName(D) ++ "' must be Read(T), Write(T), ReadField, or WriteField");
    }
}

fn normalizeExcludeDescriptors(comptime ExcludeSpec: anytype) []const type {
    const T = @TypeOf(ExcludeSpec);
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .slice and info.pointer.child == type) {
        if (ExcludeSpec.len == 0) return &.{};
        var out: [ExcludeSpec.len]type = undefined;
        for (ExcludeSpec, 0..) |E, i| {
            out[i] = normalizeOneExclude(E);
        }
        const frozen = out;
        return &frozen;
    }
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("QueryExclude expects ExcludeTypes as a tuple of component types or Read/ReadField descriptors, e.g. .{ Frozen }");
    }
    const fnames = info.@"struct".field_names;
    if (fnames.len == 0) return &.{};
    var out: [fnames.len]type = undefined;
    inline for (fnames, 0..) |fname, i| {
        const val = @field(ExcludeSpec, fname);
        if (@TypeOf(val) != type) {
            @compileError("QueryExclude exclude elements must be types");
        }
        out[i] = normalizeOneExclude(val);
    }
    const frozen = out;
    return &frozen;
}

fn normalizeOneExclude(comptime E: type) type {
    if (isAccessDescriptor(E)) {
        if (E.zecs_access_kind == .read_store) {
            return E;
        }
        @compileError("QueryExclude exclude descriptor '" ++ @typeName(E) ++ "' cannot grant write access or reference non-entity stores; pass component type T, Read(T), or ReadField(.tag, T)");
    }
    return Read(E);
}

fn QueryView(comptime include_descs: []const type, comptime exclude_descs: []const type) type {
    comptime {
        for (include_descs) |I| {
            for (exclude_descs) |E| {
                const same_tag = if (I.field_tag == null and E.field_tag == null)
                    true
                else if (I.field_tag != null and E.field_tag != null)
                    std.mem.eql(u8, I.field_tag.?, E.field_tag.?)
                else
                    false;
                if (I.Elem == E.Elem and same_tag) {
                    @compileError("QueryExclude: component " ++ @typeName(I.Elem) ++ " appears in both Include and Exclude");
                }
            }
        }
    }

    const num_inc = include_descs.len;
    const num_exc = exclude_descs.len;

    const read_only = comptime blk: {
        for (include_descs) |D| {
            if (D.is_write) break :blk false;
        }
        break :blk true;
    };

    const IncludePtrs = comptime blk: {
        var ts: [num_inc]type = undefined;
        for (include_descs, 0..) |D, i| {
            ts[i] = if (D.is_write) *SparseSet(D.Elem) else *const SparseSet(D.Elem);
        }
        break :blk @Tuple(&ts);
    };

    const ExcludePtrs = comptime blk: {
        var ts: [num_exc]type = undefined;
        for (exclude_descs, 0..) |E, i| {
            ts[i] = *const SparseSet(E.Elem);
        }
        break :blk @Tuple(&ts);
    };

    const ResultType = comptime blk: {
        var names: [num_inc + 1][]const u8 = undefined;
        var types: [num_inc + 1]type = undefined;
        names[0] = "entity";
        types[0] = EntityIdType;
        for (include_descs, 0..) |D, i| {
            names[i + 1] = std.fmt.comptimePrint("c{d}", .{i});
            types[i + 1] = if (D.is_write) *D.Elem else *const D.Elem;
        }
        break :blk @Struct(.auto, null, &names, &types, &@splat(.{}));
    };

    const IterType = struct {
        const It = @This();
        pub const Result = ResultType;

        include_ptrs: IncludePtrs,
        exclude_ptrs: ExcludePtrs,
        driver_ids: []const EntityIdType,
        driver_slot: usize,
        driver_index: usize,
        include_versions: if (track_mutations) [num_inc]usize else void,
        exclude_versions: if (track_mutations) [num_exc]usize else void,

        pub fn hasStructuralMutation(self: *const It) bool {
            if (comptime !track_mutations) return false;
            inline for (0..num_inc) |i| {
                const store = @field(self.include_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (store.structuralVersion() != self.include_versions[i]) return true;
            }
            inline for (0..num_exc) |i| {
                const store = @field(self.exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (store.structuralVersion() != self.exclude_versions[i]) return true;
            }
            return false;
        }

        pub fn next(self: *It) ?Result {
            return advanceQuery(
                self.include_ptrs,
                self.exclude_ptrs,
                self.driver_ids,
                self.driver_slot,
                &self.driver_index,
                self.include_versions,
                self.exclude_versions,
            );
        }

        fn advanceQuery(
            include_ptrs: IncludePtrs,
            exclude_ptrs: ExcludePtrs,
            driver_ids: []const EntityIdType,
            driver_slot: usize,
            driver_index: *usize,
            include_versions: if (track_mutations) [num_inc]usize else void,
            exclude_versions: if (track_mutations) [num_exc]usize else void,
        ) ?Result {
            if (comptime track_mutations) {
                inline for (0..num_inc) |i| {
                    const store = @field(include_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                    std.debug.assert(store.structuralVersion() == include_versions[i]);
                }
                inline for (0..num_exc) |i| {
                    const store = @field(exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                    std.debug.assert(store.structuralVersion() == exclude_versions[i]);
                }
            }

            while (driver_index.* < driver_ids.len) {
                const dense_idx = driver_index.*;
                const eid = driver_ids[dense_idx];
                driver_index.* = dense_idx + 1;

                var excluded = false;
                exclude_probe: inline for (0..num_exc) |i| {
                    const store = @field(exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                    if (store.contains(eid)) {
                        excluded = true;
                        break :exclude_probe;
                    }
                }
                if (excluded) continue;

                var res: Result = undefined;
                res.entity = eid;

                var all_present = true;
                probe: inline for (include_descs, 0..) |D, i| {
                    const store = @field(include_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                    if (i == driver_slot) {
                        if (comptime D.is_write) {
                            @field(res, std.fmt.comptimePrint("c{d}", .{i})) = &store.valuesMut()[dense_idx];
                        } else {
                            @field(res, std.fmt.comptimePrint("c{d}", .{i})) = &store.values()[dense_idx];
                        }
                    } else {
                        const maybe_ptr = if (comptime D.is_write) store.getMut(eid) else store.get(eid);
                        const ptr = maybe_ptr orelse {
                            all_present = false;
                            break :probe;
                        };
                        @field(res, std.fmt.comptimePrint("c{d}", .{i})) = ptr;
                    }
                }
                if (!all_present) continue;
                return res;
            }
            return null;
        }
    };

    return struct {
        const Self = @This();
        pub const zecs_access_kind: AccessKind = .query;
        pub const include_descriptors: []const type = include_descs;
        pub const exclude_descriptors: []const type = exclude_descs;
        pub const is_read_only: bool = read_only;
        pub const Result = ResultType;
        pub const Iterator = IterType;
        pub const IncludePtrsType = IncludePtrs;
        pub const ExcludePtrsType = ExcludePtrs;

        include_ptrs: IncludePtrs,
        exclude_ptrs: ExcludePtrs,
        driver_ids: []const EntityIdType,
        driver_slot: usize,
        driver_index: *usize,
        include_versions: if (track_mutations) [num_inc]usize else void,
        exclude_versions: if (track_mutations) [num_exc]usize else void,

        pub fn init(include_ptrs: IncludePtrs, exclude_ptrs: ExcludePtrs, cursor: *usize) Self {
            cursor.* = 0;
            var min_count: usize = std.math.maxInt(usize);
            var driver_idx: usize = 0;
            var inc_vers: if (track_mutations) [num_inc]usize else void = undefined;
            var exc_vers: if (track_mutations) [num_exc]usize else void = undefined;

            inline for (0..num_inc) |i| {
                const store = @field(include_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (comptime track_mutations) {
                    inc_vers[i] = store.structuralVersion();
                }
                const cnt = store.count();
                if (cnt < min_count) {
                    min_count = cnt;
                    driver_idx = i;
                }
            }
            inline for (0..num_exc) |i| {
                const store = @field(exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (comptime track_mutations) {
                    exc_vers[i] = store.structuralVersion();
                }
            }

            var driver_ids: []const EntityIdType = &.{};
            inline for (0..num_inc) |i| {
                if (i == driver_idx) {
                    const store = @field(include_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                    driver_ids = store.entities();
                }
            }

            return .{
                .include_ptrs = include_ptrs,
                .exclude_ptrs = exclude_ptrs,
                .driver_ids = driver_ids,
                .driver_slot = driver_idx,
                .driver_index = cursor,
                .include_versions = inc_vers,
                .exclude_versions = exc_vers,
            };
        }

        /// Construct a `Query` view bound directly to a `World.stores` pointer
        /// (`*Stores`, or `*const Stores` when all slots are `Read`).
        pub fn fromStores(stores_ptr: anytype, cursor: *usize) Self {
            const Stores = @typeInfo(@TypeOf(stores_ptr)).pointer.child;
            const fnames = @typeInfo(Stores).@"struct".field_names;

            var inc_ptrs: IncludePtrs = undefined;
            inline for (include_descs, 0..) |D, i| {
                const res = comptime resolveEntityStore(Stores, D.field_tag, D.Elem);
                const idx = switch (res) {
                    .ok => |v| v,
                    .err => |msg| @compileError(msg),
                };
                @field(inc_ptrs, std.fmt.comptimePrint("{d}", .{i})) = &@field(stores_ptr.*, fnames[idx]);
            }

            var exc_ptrs: ExcludePtrs = undefined;
            inline for (exclude_descs, 0..) |E, i| {
                const res = comptime resolveEntityStore(Stores, E.field_tag, E.Elem);
                const idx = switch (res) {
                    .ok => |v| v,
                    .err => |msg| @compileError(msg),
                };
                @field(exc_ptrs, std.fmt.comptimePrint("{d}", .{i})) = &@field(stores_ptr.*, fnames[idx]);
            }

            return init(inc_ptrs, exc_ptrs, cursor);
        }

        /// Advance the query cursor and yield the next matching row.
        /// Works directly on by-value system parameters `q: ecs.Query(...)`.
        pub fn next(self: Self) ?Result {
            return Iterator.advanceQuery(
                self.include_ptrs,
                self.exclude_ptrs,
                self.driver_ids,
                self.driver_slot,
                self.driver_index,
                self.include_versions,
                self.exclude_versions,
            );
        }

        /// Rewind the query cursor back to 0.
        pub fn reset(self: Self) void {
            self.driver_index.* = 0;
        }

        /// Return a fresh value-typed iterator starting at index 0 (independent of `self`'s cursor).
        pub fn iter(self: Self) Iterator {
            return .{
                .include_ptrs = self.include_ptrs,
                .exclude_ptrs = self.exclude_ptrs,
                .driver_ids = self.driver_ids,
                .driver_slot = self.driver_slot,
                .driver_index = 0,
                .include_versions = self.include_versions,
                .exclude_versions = self.exclude_versions,
            };
        }

        pub fn hasStructuralMutation(self: Self) bool {
            if (comptime !track_mutations) return false;
            inline for (0..num_inc) |i| {
                const store = @field(self.include_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (store.structuralVersion() != self.include_versions[i]) return true;
            }
            inline for (0..num_exc) |i| {
                const store = @field(self.exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (store.structuralVersion() != self.exclude_versions[i]) return true;
            }
            return false;
        }
    };
}

/// Typed system parameter view iterating entities matching every `Read`/`Write`
/// descriptor in `AccessTuple`, enforcing per-slot `*T` vs `*const T` pointers.
pub fn Query(comptime AccessTuple: anytype) type {
    const inc = comptime normalizeIncludeDescriptors(AccessTuple);
    return QueryView(inc, &.{});
}

/// Typed system parameter view iterating entities matching every `Read`/`Write`
/// descriptor in `AccessTuple` and lacking every component in `ExcludeTypes`.
pub fn QueryExclude(comptime AccessTuple: anytype, comptime ExcludeTypes: anytype) type {
    const inc = comptime normalizeIncludeDescriptors(AccessTuple);
    const exc = comptime normalizeExcludeDescriptors(ExcludeTypes);
    return QueryView(inc, exc);
}

// ---------------------------------------------------------------------------
// Group concrete system view
// ---------------------------------------------------------------------------

/// Result of comptime `Group` binding resolution against a `World`.
pub fn GroupResolveResult(comptime num_fields: usize) type {
    return union(enum) {
        ok: struct {
            group_idx: usize,
            store_indices: [num_fields]usize,
            is_writes: [num_fields]bool,
        },
        err: []const u8,
    };
}

/// Validate and resolve a `Group(group_tag, access_spec)` view against `World`.
pub fn resolveGroup(
    comptime WorldType: type,
    comptime GroupView: type,
) GroupResolveResult(GroupView.access_field_names.len) {
    const Stores = WorldType.StoresType;
    const Groups = WorldType.GroupsType;
    const gname = GroupView.group_name;
    const num_fields = GroupView.access_field_names.len;

    const gi = group_mod.findGroupIndexByName(Groups, gname) orelse {
        return .{ .err = "Group view references unknown group '" ++ gname ++ "' not declared in World.GroupsType" };
    };
    const Marker = @FieldType(Groups, gname);
    if (!@hasDecl(Marker, "is_full_owning_group") or !@hasDecl(Marker, "owned_fields")) {
        return .{ .err = "World group '" ++ gname ++ "' is not a FullOwning group" };
    }

    var store_indices: [num_fields]usize = undefined;
    var is_writes: [num_fields]bool = undefined;

    for (GroupView.access_field_names, GroupView.access_descriptors, 0..) |fname, D, i| {
        var is_owned = false;
        for (Marker.owned_fields) |owned_name| {
            if (std.mem.eql(u8, owned_name, fname)) {
                is_owned = true;
                break;
            }
        }
        if (!is_owned) {
            return .{ .err = "Group '" ++ gname ++ "' does not own field '" ++ fname ++ "'" };
        }
        const res = resolveEntityStore(Stores, fname, D.Elem);
        switch (res) {
            .ok => |idx| {
                store_indices[i] = idx;
                is_writes[i] = D.is_write;
            },
            .err => |msg| return .{ .err = "Group '" ++ gname ++ "' field '" ++ fname ++ "': " ++ msg },
        }
    }

    return .{ .ok = .{
        .group_idx = gi,
        .store_indices = store_indices,
        .is_writes = is_writes,
    } };
}

/// Standalone concrete system parameter view over a `FullOwning` group with
/// per-field `Read(T)` / `Write(T)` constness, e.g.:
///
/// ```zig
/// ecs.Group(.movers, .{
///     .pos = ecs.Write(Position),
///     .vel = ecs.Read(Velocity),
/// })
/// ```
pub fn Group(comptime group_tag: anytype, comptime access_spec: anytype) type {
    const gname = comptime extractTagName(group_tag);
    const spec_info = @typeInfo(@TypeOf(access_spec));
    if (spec_info != .@"struct" or spec_info.@"struct".is_tuple) {
        @compileError("Group expects a non-tuple struct mapping field names to Read(T)/Write(T), e.g. .{ .pos = ecs.Write(Pos), .vel = ecs.Read(Vel) }");
    }
    const spec_fnames = spec_info.@"struct".field_names;
    if (spec_fnames.len == 0) {
        @compileError("Group '" ++ gname ++ "' requires at least one field access descriptor");
    }

    const num_fields = spec_fnames.len;

    const parsed = comptime blk: {
        var names: [num_fields][]const u8 = undefined;
        var descs: [num_fields]type = undefined;
        var read_only = true;
        for (spec_fnames, 0..) |fname, i| {
            if (std.mem.eql(u8, fname, "entities")) {
                @compileError("Group '" ++ gname ++ "': field name 'entities' is reserved for slice().entities");
            }
            const val = @field(access_spec, fname);
            if (@TypeOf(val) != type) {
                @compileError("Group '" ++ gname ++ "' field '" ++ fname ++ "' must be a Read(T)/Write(T) descriptor type");
            }
            if (!isAccessDescriptor(val) or (val.zecs_access_kind != .read_store and val.zecs_access_kind != .write_store)) {
                @compileError("Group '" ++ gname ++ "' field '" ++ fname ++ "' must be Read(T), Write(T), ReadField, or WriteField");
            }
            if (val.field_tag) |ftag| {
                if (!std.mem.eql(u8, ftag, fname)) {
                    @compileError("Group '" ++ gname ++ "' field '" ++ fname ++ "' conflicts with explicit field tag '" ++ ftag ++ "'");
                }
            }
            if (val.is_write) read_only = false;
            names[i] = fname;
            descs[i] = val;
        }
        const frozen_names = names;
        const frozen_descs = descs;
        break :blk .{
            .names = &frozen_names,
            .descs = &frozen_descs,
            .read_only = read_only,
        };
    };

    const access_names: []const []const u8 = parsed.names;
    const access_descs: []const type = parsed.descs;

    const StorePtrs = comptime blk: {
        var ts: [num_fields]type = undefined;
        for (access_descs, 0..) |D, i| {
            ts[i] = if (D.is_write) *SparseSet(D.Elem) else *const SparseSet(D.Elem);
        }
        break :blk @Tuple(&ts);
    };

    const SliceType = comptime blk: {
        var fnames: [num_fields + 1][]const u8 = undefined;
        var ftypes: [num_fields + 1]type = undefined;
        fnames[0] = "entities";
        ftypes[0] = []const EntityIdType;
        for (access_names, access_descs, 0..) |fname, D, i| {
            fnames[i + 1] = fname;
            ftypes[i + 1] = if (D.is_write) []D.Elem else []const D.Elem;
        }
        break :blk @Struct(.auto, null, &fnames, &ftypes, &@splat(.{}));
    };

    return struct {
        const Self = @This();
        pub const zecs_access_kind: AccessKind = .group;
        pub const group_name: []const u8 = gname;
        pub const access_field_names: []const []const u8 = access_names;
        pub const access_descriptors: []const type = access_descs;
        pub const is_read_only: bool = parsed.read_only;
        pub const Slice = SliceType;
        pub const StorePtrsType = StorePtrs;

        store_ptrs: StorePtrs,
        size_ptr: *const usize,

        pub fn init(store_ptrs: StorePtrs, size_ptr: *const usize) Self {
            return .{
                .store_ptrs = store_ptrs,
                .size_ptr = size_ptr,
            };
        }

        /// Construct a `Group` view bound to a `*World` (or `*const World` when read-only).
        /// In runtime-safe builds, asserts no group-owned store drifted outside `World`.
        pub fn fromWorld(world_ptr: anytype) Self {
            const WorldType = @typeInfo(@TypeOf(world_ptr)).pointer.child;
            const binding = comptime switch (resolveGroup(WorldType, Self)) {
                .ok => |b| b,
                .err => |msg| @compileError(msg),
            };

            world_ptr.groups.assertNoGroupDrift(&world_ptr.stores, binding.group_idx);

            const store_fnames = @typeInfo(WorldType.StoresType).@"struct".field_names;
            var ptrs: StorePtrs = undefined;
            inline for (0..num_fields) |i| {
                const sname = store_fnames[binding.store_indices[i]];
                @field(ptrs, std.fmt.comptimePrint("{d}", .{i})) = &@field(world_ptr.stores, sname);
            }
            return init(ptrs, world_ptr.groups.groupSizePtr(binding.group_idx));
        }

        pub fn size(self: Self) usize {
            return self.size_ptr.*;
        }

        /// Aligned dense prefix slices for every requested field plus immutable `entities`.
        pub fn slice(self: Self) Slice {
            const n = self.size();
            var out: Slice = undefined;
            const first_store = @field(self.store_ptrs, "0");
            const first_entities = first_store.entities();
            std.debug.assert(n <= first_entities.len);
            out.entities = first_entities[0..n];

            inline for (access_names, access_descs, 0..) |fname, D, i| {
                const store = @field(self.store_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                if (comptime D.is_write) {
                    const vals = store.valuesMut();
                    std.debug.assert(n <= vals.len);
                    @field(out, fname) = vals[0..n];
                } else {
                    const vals = store.values();
                    std.debug.assert(n <= vals.len);
                    @field(out, fname) = vals[0..n];
                }
            }
            return out;
        }

        /// Alias for `slice()` matching `FullOwningGroup.groupSlice()`.
        pub fn groupSlice(self: Self) Slice {
            return self.slice();
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const Vec2 = struct { x: f32, y: f32 };
const Score = struct { points: u32 = 0 };
const PingEvent = struct { code: u16 };

test "access - Read and Write enforce value-only safety and omit structural methods" {
    const R = Read(Pos);
    const W = Write(Pos);

    try testing.expectEqual(AccessKind.read_store, R.zecs_access_kind);
    try testing.expectEqual(AccessKind.write_store, W.zecs_access_kind);
    try testing.expect(isAccessDescriptor(R));
    try testing.expect(isAccessDescriptor(W));
    try testing.expect(!isAccessDescriptor(Pos));

    // Read has no mutators
    try testing.expect(!@hasDecl(R, "getMut"));
    try testing.expect(!@hasDecl(R, "valuesMut"));
    try testing.expect(!@hasDecl(R, "insert"));
    try testing.expect(!@hasDecl(R, "remove"));
    try testing.expect(!@hasDecl(R, "clearRetainingCapacity"));
    try testing.expect(!@hasDecl(R, "clearAndFree"));

    // Write has value mutators, but omits all structural SparseSet ops
    try testing.expect(@hasDecl(W, "getMut"));
    try testing.expect(@hasDecl(W, "valuesMut"));
    try testing.expect(!@hasDecl(W, "insert"));
    try testing.expect(!@hasDecl(W, "remove"));
    try testing.expect(!@hasDecl(W, "swapDense"));
    try testing.expect(!@hasDecl(W, "clearRetainingCapacity"));
    try testing.expect(!@hasDecl(W, "clearAndFree"));
    try testing.expect(!@hasDecl(W, "deinit"));

    var set: SparseSet(Pos) = .empty;
    defer set.deinit(testing.allocator);
    try set.insert(testing.allocator, 1, .{ .x = 2, .y = 3 });
    try set.insert(testing.allocator, 2, .{ .x = 4, .y = 5 });

    const w = W.init(&set);
    for (w.valuesMut()) |*p| {
        p.x += 10;
    }
    w.getMut(2).?.y = 99;

    const r = R.init(&set);
    try testing.expectEqual([]const Pos, @TypeOf(r.values()));
    try testing.expectEqual([]const EntityIdType, @TypeOf(r.entities()));
    try testing.expectEqual(?*const Pos, @TypeOf(r.get(1)));
    try testing.expectEqual(@as(usize, 2), r.count());
    try testing.expect(r.contains(1));
    try testing.expect(!r.contains(99));
    try testing.expectEqual(@as(f32, 12), r.get(1).?.x);
    try testing.expectEqual(@as(f32, 99), r.get(2).?.y);
}

test "access - ReadField and WriteField disambiguate duplicate component types" {
    const DupStores = struct {
        pos: SparseSet(Vec2),
        prev_pos: SparseSet(Vec2),
        vel: SparseSet(Vel),
    };

    // Unqualified Vec2 is ambiguous
    const ambig = comptime resolveEntityStore(DupStores, null, Vec2);
    try testing.expect(ambig == .err);
    try testing.expect(std.mem.indexOf(u8, ambig.err, "Ambiguous") != null);

    // Qualified field tags resolve cleanly to distinct indices
    const r_pos = ReadField(.pos, Vec2);
    const r_prev = ReadField(.prev_pos, Vec2);
    const w_pos = WriteField(.pos, Vec2);
    try testing.expect(r_pos != r_prev);
    try testing.expectEqualStrings("pos", r_pos.field_tag.?);
    try testing.expectEqualStrings("prev_pos", r_prev.field_tag.?);
    try testing.expectEqualStrings("pos", w_pos.field_tag.?);

    const idx_pos = comptime resolveEntityStore(DupStores, r_pos.field_tag, Vec2);
    const idx_prev = comptime resolveEntityStore(DupStores, r_prev.field_tag, Vec2);
    try testing.expectEqual(@as(usize, 0), idx_pos.ok);
    try testing.expectEqual(@as(usize, 1), idx_prev.ok);

    // Wrong type or unknown field produces diagnostic error
    const bad_type = comptime resolveEntityStore(DupStores, "pos", Vel);
    try testing.expect(bad_type == .err);
    const bad_field = comptime resolveEntityStore(DupStores, "missing", Vec2);
    try testing.expect(bad_field == .err);
}

test "access - ReadSingleton, WriteSingleton, and field-tag variants" {
    const RS = ReadSingleton(Score);
    const WS = WriteSingleton(Score);

    try testing.expect(!@hasDecl(RS, "getMut"));
    try testing.expect(!@hasDecl(RS, "set"));
    try testing.expect(@hasDecl(WS, "getMut"));
    try testing.expect(@hasDecl(WS, "set"));

    var s = Singleton(Score).init(testing.allocator);
    defer s.deinit(testing.allocator);

    const ws = WS.init(&s);
    ws.getMut().points = 42;
    const rs = RS.init(&s);
    try testing.expectEqual(*const Score, @TypeOf(rs.get()));
    try testing.expectEqual(@as(u32, 42), rs.get().points);

    ws.set(.{ .points = 100 });
    try testing.expectEqual(@as(u32, 100), rs.get().points);

    const DupSingletons = struct {
        a: Singleton(Score),
        b: Singleton(Score),
    };
    try testing.expect((comptime resolveSingletonStore(DupSingletons, null, Score)) == .err);
    try testing.expectEqual(@as(usize, 0), (comptime resolveSingletonStore(DupSingletons, ReadSingletonField(.a, Score).field_tag, Score)).ok);
    try testing.expectEqual(@as(usize, 1), (comptime resolveSingletonStore(DupSingletons, WriteSingletonField(.b, Score).field_tag, Score)).ok);
}

test "access - EventReader and EventWriter read and stage events cleanly" {
    var q: EventQueue(PingEvent) = .empty;
    defer q.deinit(testing.allocator);

    const writer = EventWriter(PingEvent).init(&q, testing.allocator);
    try testing.expect(writer.isEmpty());
    try writer.push(.{ .code = 10 });
    try writer.appendSlice(&.{ .{ .code = 20 }, .{ .code = 30 } });
    try testing.expectEqual(@as(usize, 3), writer.len());
    try testing.expect(!writer.isEmpty());

    const reader = EventReader(PingEvent).init(&q);
    try testing.expectEqual([]const PingEvent, @TypeOf(reader.items()));
    try testing.expectEqual(@as(usize, 3), reader.len());
    try testing.expect(!reader.isEmpty());
    try testing.expectEqual(@as(u16, 10), reader.items()[0].code);
    try testing.expectEqual(@as(u16, 30), reader.items()[2].code);

    const EventStores = struct {
        pings: Singleton(EventQueue(PingEvent)),
    };
    try testing.expectEqual(@as(usize, 0), (comptime resolveEventQueueStore(EventStores, PingEvent)).ok);
    try testing.expect((comptime resolveEventQueueStore(EventStores, u32)) == .err);
}

const World = @import("../world.zig").World;
const FullOwning = group_mod.FullOwning;
const FrozenTag = struct {};

test "access - Query mixed Read/Write enforces per-slot constness and supports by-value next() and iter()" {
    const Stores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        frozen: SparseSet(FrozenTag),
    };
    const W = World(.{ .stores = Stores });
    var world = W.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();

    try world.addComponent(e0, .pos, .{ .x = 1, .y = 2 });
    try world.addComponent(e0, .vel, .{ .dx = 10, .dy = 20 });

    try world.addComponent(e1, .pos, .{ .x = 3, .y = 4 });
    // e1 has no vel -> skipped

    try world.addComponent(e2, .pos, .{ .x = 5, .y = 6 });
    try world.addComponent(e2, .vel, .{ .dx = 30, .dy = 40 });

    const Q = Query(.{ Write(Pos), Read(Vel) });
    try testing.expectEqual(AccessKind.query, Q.zecs_access_kind);
    try testing.expect(!Q.is_read_only);

    // By-value const `q` works directly with `while (q.next()) |row|` (same as system param!)
    var cursor: usize = 0;
    const q = Q.fromStores(&world.stores, &cursor);
    var visited: usize = 0;
    while (q.next()) |row| {
        try testing.expectEqual(*Pos, @TypeOf(row.c0));
        try testing.expectEqual(*const Vel, @TypeOf(row.c1));
        row.c0.x += row.c1.dx;
        row.c0.y += row.c1.dy;
        visited += 1;
    }
    try testing.expectEqual(@as(usize, 2), visited);
    try testing.expectEqual(@as(f32, 11), world.getComponent(e0, .pos).?.x);
    try testing.expectEqual(@as(f32, 3), world.getComponent(e1, .pos).?.x);
    try testing.expectEqual(@as(f32, 35), world.getComponent(e2, .pos).?.x);

    // Independent value iterator via q.iter() starts at 0 without resetting q
    var it = q.iter();
    var count2: usize = 0;
    while (it.next()) |_| count2 += 1;
    try testing.expectEqual(@as(usize, 2), count2);

    // Read-only Query binds against *const Stores
    const ROQ = Query(.{ Read(Pos), Read(Vel) });
    try testing.expect(ROQ.is_read_only);
    const const_stores: *const Stores = &world.stores;
    var ro_cursor: usize = 0;
    const ro_q = ROQ.fromStores(const_stores, &ro_cursor);
    var sum_x: f32 = 0;
    while (ro_q.next()) |row| {
        try testing.expectEqual(*const Pos, @TypeOf(row.c0));
        try testing.expectEqual(*const Vel, @TypeOf(row.c1));
        sum_x += row.c0.x;
    }
    try testing.expectEqual(@as(f32, 46), sum_x);
}

test "access - QueryExclude filters excluded entities and supports ZST and field-tag descriptors" {
    const Stores = struct {
        pos: SparseSet(Vec2),
        prev_pos: SparseSet(Vec2),
        frozen: SparseSet(FrozenTag),
    };
    const W = World(.{ .stores = Stores });
    var world = W.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();

    try world.addComponent(e0, .pos, .{ .x = 10, .y = 0 });
    try world.addComponent(e0, .prev_pos, .{ .x = 1, .y = 0 });

    try world.addComponent(e1, .pos, .{ .x = 20, .y = 0 });
    try world.addComponent(e1, .prev_pos, .{ .x = 2, .y = 0 });
    try world.addComponent(e1, .frozen, .{});

    const Q = QueryExclude(.{ WriteField(.pos, Vec2), ReadField(.prev_pos, Vec2) }, .{FrozenTag});
    var cursor: usize = 0;
    const q = Q.fromStores(&world.stores, &cursor);

    var matched: usize = 0;
    while (q.next()) |row| {
        try testing.expectEqual(e0.id, row.entity);
        row.c0.x += row.c1.x;
        matched += 1;
    }
    try testing.expectEqual(@as(usize, 1), matched);
    try testing.expectEqual(@as(f32, 11), world.getComponent(e0, .pos).?.x);
    try testing.expectEqual(@as(f32, 20), world.getComponent(e1, .pos).?.x);
}

test "access - Group exposes aligned slices with per-field constness and validates bindings" {
    const Stores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        orphan: SparseSet(u32),
    };
    const Groups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    const W = World(.{ .stores = Stores, .groups = Groups });

    const MoverView = Group(.movers, .{
        .pos = Write(Pos),
        .vel = Read(Vel),
    });
    try testing.expectEqual(AccessKind.group, MoverView.zecs_access_kind);
    try testing.expect(!MoverView.is_read_only);

    var world = W.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();

    try world.addComponent(e0, .pos, .{ .x = 1, .y = 2 });
    try world.addComponent(e0, .vel, .{ .dx = 10, .dy = 20 });

    try world.addComponent(e1, .pos, .{ .x = 99, .y = 99 }); // incomplete -> not in group

    try world.addComponent(e2, .pos, .{ .x = 3, .y = 4 });
    try world.addComponent(e2, .vel, .{ .dx = 30, .dy = 40 });

    const mv = MoverView.fromWorld(&world);
    const g = mv.slice();
    try testing.expectEqual([]const EntityIdType, @TypeOf(g.entities));
    try testing.expectEqual([]Pos, @TypeOf(g.pos));
    try testing.expectEqual([]const Vel, @TypeOf(g.vel));
    try testing.expectEqual(@as(usize, 2), mv.size());
    try testing.expectEqual(@as(usize, 2), g.entities.len);
    try testing.expectEqual(@as(usize, 2), g.pos.len);
    try testing.expectEqual(@as(usize, 2), g.vel.len);

    for (g.pos, g.vel) |*p, v| {
        p.x += v.dx;
        p.y += v.dy;
    }
    try testing.expectEqual(@as(f32, 11), world.getComponent(e0, .pos).?.x);
    try testing.expectEqual(@as(f32, 99), world.getComponent(e1, .pos).?.x);
    try testing.expectEqual(@as(f32, 33), world.getComponent(e2, .pos).?.x);

    // Read-only Group works against *const World
    const ReadOnlyMovers = Group(.movers, .{ .pos = Read(Pos), .vel = Read(Vel) });
    try testing.expect(ReadOnlyMovers.is_read_only);
    const const_world: *const W = &world;
    const ro_g = ReadOnlyMovers.fromWorld(const_world).slice();
    try testing.expectEqual([]const Pos, @TypeOf(ro_g.pos));
    try testing.expectEqual(@as(usize, 2), ro_g.entities.len);

    // Validation diagnostics: unknown group, unowned field, mismatched component type
    const UnknownGroup = Group(.unknown, .{ .pos = Read(Pos) });
    const res_unknown = comptime resolveGroup(W, UnknownGroup);
    try testing.expect(res_unknown == .err);
    try testing.expect(std.mem.indexOf(u8, res_unknown.err, "unknown") != null);

    const UnownedField = Group(.movers, .{ .orphan = Read(u32) });
    const res_unowned = comptime resolveGroup(W, UnownedField);
    try testing.expect(res_unowned == .err);
    try testing.expect(std.mem.indexOf(u8, res_unowned.err, "orphan") != null);

    const BadType = Group(.movers, .{ .pos = Read(Vel) });
    const res_bad_type = comptime resolveGroup(W, BadType);
    try testing.expect(res_bad_type == .err);
    try testing.expect(std.mem.indexOf(u8, res_bad_type.err, "pos") != null);
}
