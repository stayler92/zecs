//! Comptime parameter reflection and dependency/conflict graph analysis.
//!
//! Given a `World`, a `RunCtx` type (or `void`), and a stage's list of system
//! structs, `ConflictGraph` inspects every `System.run` signature at compile
//! time:
//! - Classifies stateless vs stateful (`self: *@This()` / `*const @This()`),
//!   optional `RunCtx`, `*Commands(SubsetStores)`, exclusive `*World`, and all
//!   `access.zig` views (`Read`, `Write`, `ReadSingleton`, `WriteSingleton`,
//!   `Entities`, `Group`, `EventReader`, `EventWriter`).
//! - Expands `Group` views to their underlying `Stores` fields.
//! - Rejects intra-system aliasing (e.g. `Write(T)` + `Read(T)` on the same
//!   store), missing/ambiguous stores, invalid groups, incompatible `Commands`,
//!   and unrecognized parameter types.
//! - Builds declaration-order dependency edges `i -> j` (`i < j`), prunes all
//!   redundant transitive edges, and freezes comptime `roots`, `in_degrees`,
//!   `dependents`, `levels`, `affinities`, and `formatPlan()`.
const std = @import("std");
const access = @import("access.zig");
const ThreadAffinity = access.ThreadAffinity;
const AccessKind = access.AccessKind;
const commands_mod = @import("../command/commands.zig");

pub const ParamKind = enum {
    self_mut,
    self_const,
    run_ctx,
    world_exclusive,
    commands,
    read_store,
    write_store,
    read_singleton,
    write_singleton,
    entities,
    group,
    event_reader,
    event_writer,
};

pub const ParamInfo = struct {
    kind: ParamKind,
    param_type: type,
    store_idx: usize = 0,
    group_idx: usize = 0,
};

pub const SystemMeta = struct {
    system_type: type,
    has_self: bool,
    self_is_const: bool,
    is_exclusive: bool,
    is_read_only: bool,
    returns_error: bool,
    affinity: ThreadAffinity,
    uses_commands: bool,
    uses_event_writer: bool,
    params: []const ParamInfo,
};

/// Normalize a tuple (`.{ SysA, SysB }`) or slice (`&.{ SysA, SysB }`) of system types.
pub fn normalizeSystemTypes(comptime Systems: anytype) []const type {
    const T = @TypeOf(Systems);
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .slice and info.pointer.child == type) {
        return Systems;
    }
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("Stage systems must be a tuple of system struct types, e.g. .{ MoveSystem, CollideSystem }");
    }
    const fnames = info.@"struct".field_names;
    if (fnames.len == 0) return &.{};
    var out: [fnames.len]type = undefined;
    inline for (fnames, 0..) |fname, i| {
        const val = @field(Systems, fname);
        if (@TypeOf(val) != type) {
            @compileError("Stage system entries must be types");
        }
        out[i] = val;
    }
    const frozen = out;
    return &frozen;
}

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn isCommandsType(comptime T: type) bool {
    return isContainer(T) and @hasDecl(T, "is_commands") and T.is_commands;
}

fn extractThreadAffinity(comptime System: type) union(enum) { ok: ThreadAffinity, err: []const u8 } {
    if (!@hasDecl(System, "thread_affinity")) {
        return .{ .ok = .any_thread };
    }
    const val = System.thread_affinity;
    const T = @TypeOf(val);
    if (T == ThreadAffinity) {
        return .{ .ok = val };
    }
    if (@typeInfo(T) == .enum_literal) {
        const name = @tagName(val);
        if (std.mem.eql(u8, name, "any_thread")) return .{ .ok = .any_thread };
        if (std.mem.eql(u8, name, "main_thread")) return .{ .ok = .main_thread };
        return .{ .err = "System '" ++ @typeName(System) ++ "': invalid thread_affinity '." ++ name ++ "'; expected .any_thread or .main_thread" };
    }
    return .{ .err = "System '" ++ @typeName(System) ++ "': thread_affinity must be ThreadAffinity (.any_thread or .main_thread)" };
}

fn SystemAnalysisOutcome(comptime num_stores: usize) type {
    return union(enum) {
        ok: struct {
            meta: SystemMeta,
            reads: [num_stores]bool,
            writes: [num_stores]bool,
        },
        err: []const u8,
    };
}

fn analyzeSystem(
    comptime World: type,
    comptime RunCtx: type,
    comptime System: type,
) SystemAnalysisOutcome(@typeInfo(World.StoresType).@"struct".field_names.len) {
    const Stores = World.StoresType;
    const store_names = @typeInfo(Stores).@"struct".field_names;
    const num_stores = store_names.len;

    if (@typeInfo(System) != .@"struct") {
        return .{ .err = "System '" ++ @typeName(System) ++ "' must be a struct declaring `pub fn run(...)`" };
    }
    if (!@hasDecl(System, "run")) {
        return .{ .err = "System '" ++ @typeName(System) ++ "' is missing `pub fn run(...)`" };
    }
    const run_info = @typeInfo(@TypeOf(System.run));
    if (run_info != .@"fn") {
        return .{ .err = "System '" ++ @typeName(System) ++ "': `run` must be a function" };
    }
    const fn_info = run_info.@"fn";
    if (fn_info.is_generic or fn_info.attrs.varargs) {
        return .{ .err = "System '" ++ @typeName(System) ++ "': `run` cannot be generic or variadic" };
    }

    const ret_type = fn_info.return_type orelse {
        return .{ .err = "System '" ++ @typeName(System) ++ "': `run` must have a concrete return type (`void` or `!void`)" };
    };
    const returns_error = switch (@typeInfo(ret_type)) {
        .void => false,
        .error_union => |eu| blk: {
            if (eu.payload != void) {
                return .{ .err = "System '" ++ @typeName(System) ++ "': `run` error union payload must be `void`" };
            }
            break :blk true;
        },
        else => return .{ .err = "System '" ++ @typeName(System) ++ "': `run` must return `void` or `!void`" },
    };

    const affinity = switch (extractThreadAffinity(System)) {
        .ok => |a| a,
        .err => |msg| return .{ .err = msg },
    };

    var reads: [num_stores]bool = @splat(false);
    var writes: [num_stores]bool = @splat(false);
    var params_buf: [fn_info.param_types.len]ParamInfo = undefined;

    var has_self = false;
    var self_is_const = false;
    var is_exclusive = false;
    var has_store_or_cmd_access = false;
    var is_read_only = true;
    var uses_commands = false;
    var uses_event_writer = false;

    for (fn_info.param_types, 0..) |maybe_P, pi| {
        const P = maybe_P orelse {
            return .{ .err = "System '" ++ @typeName(System) ++ "': generic `anytype` parameter is not supported" };
        };

        // 1. Stateful `self` (must be param 0)
        if (pi == 0 and P == *System) {
            has_self = true;
            self_is_const = false;
            params_buf[pi] = .{ .kind = .self_mut, .param_type = P };
            continue;
        }
        if (pi == 0 and P == *const System) {
            has_self = true;
            self_is_const = true;
            params_buf[pi] = .{ .kind = .self_const, .param_type = P };
            continue;
        }

        // 2. Typed RunCtx
        if (RunCtx != void and P == RunCtx) {
            params_buf[pi] = .{ .kind = .run_ctx, .param_type = P };
            continue;
        }

        // 3. Exclusive *World
        if (P == *World) {
            if (is_exclusive) {
                return .{ .err = "System '" ++ @typeName(System) ++ "': duplicate exclusive `*World` parameter" };
            }
            if (has_store_or_cmd_access) {
                return .{ .err = "System '" ++ @typeName(System) ++ "': exclusive `*World` cannot be combined with store, entities, group, event, or Commands parameters (aliasing conflict)" };
            }
            is_exclusive = true;
            is_read_only = false;
            for (0..num_stores) |k| writes[k] = true;
            params_buf[pi] = .{ .kind = .world_exclusive, .param_type = P };
            continue;
        }
        if (P == *const World) {
            return .{ .err = "System '" ++ @typeName(System) ++ "': `*const World` is not a schedule parameter; declare read-only views (Read, ReadSingleton, Entities, Group, EventReader)" };
        }

        // 4. Pointer parameters: *Commands(SubsetStores)
        if (@typeInfo(P) == .pointer and @typeInfo(P).pointer.size == .one) {
            const ptr_info = @typeInfo(P).pointer;
            const Child = ptr_info.child;

            if (isCommandsType(Child)) {
                if (ptr_info.attrs.@"const") {
                    return .{ .err = "System '" ++ @typeName(System) ++ "': `*const Commands` is invalid; use mutable `*Commands(SubsetStores)`" };
                }
                if (is_exclusive) {
                    return .{ .err = "System '" ++ @typeName(System) ++ "': exclusive `*World` cannot be combined with `*Commands`" };
                }
                if (commands_mod.validateFlushCompatibilityMessage(Stores, Child.StoresType)) |msg| {
                    return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg };
                }
                has_store_or_cmd_access = true;
                uses_commands = true;
                is_read_only = false;
                params_buf[pi] = .{ .kind = .commands, .param_type = P };
                continue;
            }
        }

        // 5. Concrete access descriptors from access.zig
        if (access.isAccessDescriptor(P)) {
            if (is_exclusive) {
                return .{ .err = "System '" ++ @typeName(System) ++ "': exclusive `*World` cannot be combined with access view '" ++ @typeName(P) ++ "' (aliasing conflict)" };
            }
            has_store_or_cmd_access = true;
            switch (P.zecs_access_kind) {
                .read_store => {
                    const idx = switch (access.resolveEntityStore(Stores, P.field_tag, P.Elem)) {
                        .ok => |v| v,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    if (recordStoreAccess(store_names, System, idx, false, &reads, &writes)) |err_msg| {
                        return .{ .err = err_msg };
                    }
                    params_buf[pi] = .{ .kind = .read_store, .param_type = P, .store_idx = idx };
                },
                .write_store => {
                    const idx = switch (access.resolveEntityStore(Stores, P.field_tag, P.Elem)) {
                        .ok => |v| v,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    if (recordStoreAccess(store_names, System, idx, true, &reads, &writes)) |err_msg| {
                        return .{ .err = err_msg };
                    }
                    is_read_only = false;
                    params_buf[pi] = .{ .kind = .write_store, .param_type = P, .store_idx = idx };
                },
                .read_singleton => {
                    const idx = switch (access.resolveSingletonStore(Stores, P.field_tag, P.Elem)) {
                        .ok => |v| v,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    if (recordStoreAccess(store_names, System, idx, false, &reads, &writes)) |err_msg| {
                        return .{ .err = err_msg };
                    }
                    params_buf[pi] = .{ .kind = .read_singleton, .param_type = P, .store_idx = idx };
                },
                .write_singleton => {
                    const idx = switch (access.resolveSingletonStore(Stores, P.field_tag, P.Elem)) {
                        .ok => |v| v,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    if (recordStoreAccess(store_names, System, idx, true, &reads, &writes)) |err_msg| {
                        return .{ .err = err_msg };
                    }
                    is_read_only = false;
                    params_buf[pi] = .{ .kind = .write_singleton, .param_type = P, .store_idx = idx };
                },
                .entities => {
                    // World.generations.items is immutable during non-exclusive stages
                    // (including concurrent EntityReserver.reserve()), so no store
                    // conflict bits are set and is_read_only stays true. Exclusive
                    // *World systems already serialize against every system in the stage.
                    params_buf[pi] = .{ .kind = .entities, .param_type = P };
                },
                .group => {
                    const binding = switch (access.resolveGroup(World, P)) {
                        .ok => |b| b,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    for (binding.store_indices, binding.is_writes) |sidx, is_w| {
                        if (recordStoreAccess(store_names, System, sidx, is_w, &reads, &writes)) |err_msg| {
                            return .{ .err = err_msg };
                        }
                        if (is_w) is_read_only = false;
                    }
                    params_buf[pi] = .{ .kind = .group, .param_type = P, .group_idx = binding.group_idx };
                },
                .event_reader => {
                    const idx = switch (access.resolveEventQueueStore(Stores, P.Elem)) {
                        .ok => |v| v,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    if (recordStoreAccess(store_names, System, idx, false, &reads, &writes)) |err_msg| {
                        return .{ .err = err_msg };
                    }
                    params_buf[pi] = .{ .kind = .event_reader, .param_type = P, .store_idx = idx };
                },
                .event_writer => {
                    const idx = switch (access.resolveEventQueueStore(Stores, P.Elem)) {
                        .ok => |v| v,
                        .err => |msg| return .{ .err = "System '" ++ @typeName(System) ++ "': " ++ msg },
                    };
                    // EventWriter stages into a per-system buffer and never touches
                    // World's EventQueue during the stage, so no store conflict bit is set.
                    uses_event_writer = true;
                    is_read_only = false;
                    params_buf[pi] = .{ .kind = .event_writer, .param_type = P, .store_idx = idx };
                },
            }
            continue;
        }

        // 6. Unrecognized parameter type
        return .{ .err = "System '" ++ @typeName(System) ++ "': unrecognized parameter type '" ++ @typeName(P) ++ "' (not RunCtx, *World, *Commands, or a zecs access view)" };
    }

    const frozen_params = params_buf;
    return .{ .ok = .{
        .meta = .{
            .system_type = System,
            .has_self = has_self,
            .self_is_const = self_is_const,
            .is_exclusive = is_exclusive,
            .is_read_only = is_read_only,
            .returns_error = returns_error,
            .affinity = affinity,
            .uses_commands = uses_commands,
            .uses_event_writer = uses_event_writer,
            .params = &frozen_params,
        },
        .reads = reads,
        .writes = writes,
    } };
}

fn recordStoreAccess(
    comptime store_names: []const []const u8,
    comptime System: type,
    comptime store_idx: usize,
    comptime is_write: bool,
    reads: anytype,
    writes: anytype,
) ?[]const u8 {
    const sname = store_names[store_idx];
    if (is_write) {
        if (writes[store_idx] or reads[store_idx]) {
            return "System '" ++ @typeName(System) ++ "': intra-system aliasing conflict on store '" ++ sname ++ "' (mutable borrow overlaps another access)";
        }
        writes[store_idx] = true;
    } else {
        if (writes[store_idx]) {
            return "System '" ++ @typeName(System) ++ "': intra-system aliasing conflict on store '" ++ sname ++ "' (read overlaps mutable borrow)";
        }
        reads[store_idx] = true;
    }
    return null;
}

/// Conservative comptime eval branch quota scaled for a stage of `num_systems`
/// systems over `num_stores` stores.
pub fn stageBranchQuota(comptime num_systems: usize, comptime num_stores: usize) u32 {
    const n: u64 = num_systems + 1;
    const m: u64 = num_stores + 4;
    const budget: u64 = 10_000 + n * m * 64 + n * n * m * 8 + n * n * n * 4;
    return @intCast(@min(budget, std.math.maxInt(u32)));
}

/// Returns an error diagnostic message if any system in `Systems` fails comptime
/// validation against `(World, RunCtx)`, else `null`.
pub fn validateStageMessage(
    comptime World: type,
    comptime RunCtx: type,
    comptime Systems: anytype,
) ?[]const u8 {
    const sys_types = normalizeSystemTypes(Systems);
    if (sys_types.len > std.math.maxInt(u16)) {
        return "Stage supports at most 65535 systems";
    }
    const M = @typeInfo(World.StoresType).@"struct".field_names.len;
    @setEvalBranchQuota(stageBranchQuota(sys_types.len, M));
    for (sys_types) |S| {
        switch (analyzeSystem(World, RunCtx, S)) {
            .ok => {},
            .err => |msg| return msg,
        }
    }
    return null;
}

/// Comptime-computed acyclic dependency graph for a stage of `N` systems over
/// `(World, RunCtx)` with declaration-order edges and transitive reduction.
pub fn ConflictGraph(
    comptime World: type,
    comptime RunCtx: type,
    comptime Systems: anytype,
) type {
    const sys_types = comptime normalizeSystemTypes(Systems);
    const N = sys_types.len;
    if (N > std.math.maxInt(u16)) {
        @compileError("Stage supports at most 65535 systems");
    }
    const M = @typeInfo(World.StoresType).@"struct".field_names.len;

    const computed = comptime blk: {
        @setEvalBranchQuota(stageBranchQuota(N, M));
        var metas: [N]SystemMeta = undefined;
        var reads: [N][M]bool = undefined;
        var writes: [N][M]bool = undefined;
        var affs: [N]ThreadAffinity = undefined;
        var any_main = false;
        var all_main = (N > 0);
        var any_excl = false;
        var read_only = true;
        var any_cmds = false;
        var any_ev_writer = false;

        for (sys_types, 0..) |S, i| {
            const out = switch (analyzeSystem(World, RunCtx, S)) {
                .ok => |o| o,
                .err => |msg| @compileError(msg),
            };
            metas[i] = out.meta;
            reads[i] = out.reads;
            writes[i] = out.writes;
            affs[i] = out.meta.affinity;
            if (out.meta.affinity == .main_thread) {
                any_main = true;
            } else {
                all_main = false;
            }
            if (out.meta.is_exclusive) any_excl = true;
            if (!out.meta.is_read_only) read_only = false;
            if (out.meta.uses_commands) any_cmds = true;
            if (out.meta.uses_event_writer) any_ev_writer = true;
        }

        // 1. Raw declaration-order conflict matrix (strictly upper triangular: i < j)
        var adj: [N][N]bool = @splat(@splat(false));
        for (0..N) |i| {
            for (i + 1..N) |j| {
                var conflicts = metas[i].is_exclusive or metas[j].is_exclusive;
                if (!conflicts) {
                    for (0..M) |k| {
                        if ((writes[i][k] and (reads[j][k] or writes[j][k])) or
                            (reads[i][k] and writes[j][k]))
                        {
                            conflicts = true;
                            break;
                        }
                    }
                }
                adj[i][j] = conflicts;
            }
        }

        // 2. Transitive closure (reachability on upper-triangular DAG)
        var reach: [N][N]bool = adj;
        if (N > 2) {
            for (0..N) |k| {
                for (0..k) |i| {
                    if (reach[i][k]) {
                        for (k + 1..N) |j| {
                            if (reach[k][j]) {
                                reach[i][j] = true;
                            }
                        }
                    }
                }
            }
        }

        // 3. Exact transitive reduction: keep edge (i, j) iff no k in (i, j) with reach[i][k] and reach[k][j]
        var reduced: [N][N]bool = adj;
        if (N > 2) {
            for (0..N) |i| {
                for (i + 1..N) |j| {
                    if (!adj[i][j]) continue;
                    for (i + 1..j) |k| {
                        if (reach[i][k] and reach[k][j]) {
                            reduced[i][j] = false;
                            break;
                        }
                    }
                }
            }
        }

        // 4. Freeze in_degrees, roots, dependents, and topological levels
        var in_deg: [N]u16 = @splat(0);
        var root_count: usize = 0;
        var lvls: [N]u16 = @splat(0);
        var max_lvl: u16 = 0;

        for (0..N) |j| {
            var deg: u16 = 0;
            var lvl: u16 = 0;
            for (0..j) |i| {
                if (reduced[i][j]) {
                    deg += 1;
                    if (lvls[i] + 1 > lvl) lvl = lvls[i] + 1;
                }
            }
            in_deg[j] = deg;
            lvls[j] = lvl;
            if (lvl > max_lvl) max_lvl = lvl;
            if (deg == 0) root_count += 1;
        }

        var roots_arr: [root_count]u16 = undefined;
        var r_idx: usize = 0;
        for (0..N) |i| {
            if (in_deg[i] == 0) {
                roots_arr[r_idx] = @intCast(i);
                r_idx += 1;
            }
        }
        const frozen_roots = roots_arr;

        var deps_arr: [N][]const u16 = undefined;
        for (0..N) |i| {
            var cnt: usize = 0;
            for (i + 1..N) |j| {
                if (reduced[i][j]) cnt += 1;
            }
            var dep_list: [cnt]u16 = undefined;
            var d_idx: usize = 0;
            for (i + 1..N) |j| {
                if (reduced[i][j]) {
                    dep_list[d_idx] = @intCast(j);
                    d_idx += 1;
                }
            }
            const frozen_deps = dep_list;
            deps_arr[i] = &frozen_deps;
        }

        break :blk .{
            .metas = metas,
            .in_deg = in_deg,
            .roots = &frozen_roots,
            .deps = deps_arr,
            .affs = affs,
            .lvls = lvls,
            .max_lvl = max_lvl,
            .any_main = any_main,
            .all_main = all_main,
            .any_excl = any_excl,
            .read_only = read_only,
            .any_cmds = any_cmds,
            .any_ev_writer = any_ev_writer,
        };
    };

    return struct {
        pub const system_count: usize = N;
        pub const system_types: []const type = sys_types;
        pub const system_meta: [N]SystemMeta = computed.metas;
        pub const in_degrees: [N]u16 = computed.in_deg;
        pub const roots: []const u16 = computed.roots;
        pub const dependents: [N][]const u16 = computed.deps;
        pub const affinities: [N]ThreadAffinity = computed.affs;
        pub const levels: [N]u16 = computed.lvls;
        pub const max_level: u16 = computed.max_lvl;
        pub const has_main_thread: bool = computed.any_main;
        pub const all_main_thread: bool = computed.all_main;
        pub const has_exclusive: bool = computed.any_excl;
        pub const is_read_only: bool = computed.read_only;
        pub const has_commands: bool = computed.any_cmds;
        pub const has_event_writers: bool = computed.any_ev_writer;

        /// Comptime-formatted execution plan summarizing roots, levels, affinities, and edges.
        pub fn formatPlan() []const u8 {
            return comptime blk: {
                if (N == 0) break :blk "(empty stage)\n";
                const n64: u64 = N + 1;
                @setEvalBranchQuota(@intCast(@min(@as(u64, 10_000) + n64 * (n64 + 1) * 2000, std.math.maxInt(u32))));
                var out: []const u8 = "";
                for (0..N) |i| {
                    const aff_str = if (affinities[i] == .main_thread) "main" else "any";
                    const excl_str = if (system_meta[i].is_exclusive) " [exclusive]" else "";
                    out = out ++ std.fmt.comptimePrint(
                        "  [{d}] lvl={d} in={d} ({s}){s} {s}",
                        .{ i, levels[i], in_degrees[i], aff_str, excl_str, @typeName(sys_types[i]) },
                    );
                    if (dependents[i].len > 0) {
                        out = out ++ " -> [";
                        for (dependents[i], 0..) |dep, di| {
                            if (di > 0) out = out ++ ", ";
                            out = out ++ std.fmt.comptimePrint("{d}", .{dep});
                        }
                        out = out ++ "]";
                    }
                    out = out ++ "\n";
                }
                break :blk out;
            };
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;
const Singleton = @import("../store/singleton.zig").Singleton;
const EventQueue = @import("../event/event_queue.zig").EventQueue;
const FullOwning = @import("../group/group.zig").FullOwning;
const world_mod = @import("../world.zig");
const Commands = commands_mod.Commands;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const Health = struct { hp: i32 };
const Score = struct { total: u32 = 0 };
const SoundEvent = struct { id: u16 };
const Unregistered = struct { v: u8 };

const TestStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    health: SparseSet(Health),
    score: Singleton(Score),
    sounds: Singleton(EventQueue(SoundEvent)),
};

const TestGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
};

const TestWorld = world_mod.World(.{ .stores = TestStores, .groups = TestGroups });
const SimCtx = struct { dt: f32 };

test "ConflictGraph - disjoint writers sharing a reader have zero edges" {
    const SysA = struct {
        pub fn run(_: access.Write(Pos), _: access.Read(Vel)) void {}
    };
    const SysB = struct {
        pub fn run(_: access.Write(Health), _: access.Read(Vel)) void {}
    };

    const G = ConflictGraph(TestWorld, SimCtx, .{ SysA, SysB });
    try testing.expectEqual(@as(usize, 2), G.system_count);
    try testing.expectEqualSlices(u16, &.{ 0, 1 }, G.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 0 }, &G.in_degrees);
    try testing.expectEqual(@as(usize, 0), G.dependents[0].len);
    try testing.expectEqual(@as(usize, 0), G.dependents[1].len);
    try testing.expectEqual(@as(u16, 0), G.max_level);
    try testing.expect(!G.is_read_only);
}

test "ConflictGraph - W -> R -> W prunes redundant transitive edge A -> C" {
    const SysA = struct {
        pub fn run(_: access.Write(Pos)) void {}
    };
    const SysB = struct {
        pub fn run(_: access.Read(Pos)) void {}
    };
    const SysC = struct {
        pub fn run(_: access.Write(Pos)) void {}
    };

    const G = ConflictGraph(TestWorld, void, .{ SysA, SysB, SysC });
    try testing.expectEqualSlices(u16, &.{0}, G.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 1 }, &G.in_degrees);
    try testing.expectEqualSlices(u16, &.{1}, G.dependents[0]); // A -> B ONLY (A -> C pruned!)
    try testing.expectEqualSlices(u16, &.{2}, G.dependents[1]); // B -> C
    try testing.expectEqual(@as(usize, 0), G.dependents[2].len);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, &G.levels);
    try testing.expectEqual(@as(u16, 2), G.max_level);
}

test "ConflictGraph - Group access expands to underlying stores with per-field R/W" {
    const SysGroup = struct {
        pub fn run(_: access.Group(.movers, .{
            .pos = access.Write(Pos),
            .vel = access.Read(Vel),
        })) void {}
    };
    const SysReadPos = struct {
        pub fn run(_: access.Read(Pos)) void {}
    };
    const SysReadVel = struct {
        pub fn run(_: access.Read(Vel)) void {}
    };

    const G = ConflictGraph(TestWorld, void, .{ SysGroup, SysReadPos, SysReadVel });
    // Group writes .pos -> edge 0 -> 1; Group reads .vel -> NO edge 0 -> 2!
    try testing.expectEqualSlices(u16, &.{ 0, 2 }, G.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 0 }, &G.in_degrees);
    try testing.expectEqualSlices(u16, &.{1}, G.dependents[0]);
    try testing.expectEqual(@as(usize, 0), G.dependents[1].len);
    try testing.expectEqual(@as(usize, 0), G.dependents[2].len);
}

test "ConflictGraph - exclusive *World forms full barrier A -> Excl -> B" {
    const SysA = struct {
        pub fn run(_: access.Read(Pos)) void {}
    };
    const SysExcl = struct {
        pub fn run(_: *TestWorld) void {}
    };
    const SysB = struct {
        pub fn run(_: access.Read(Health)) void {}
    };

    const G = ConflictGraph(TestWorld, void, .{ SysA, SysExcl, SysB });
    try testing.expect(G.has_exclusive);
    try testing.expectEqualSlices(u16, &.{0}, G.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 1 }, &G.in_degrees);
    try testing.expectEqualSlices(u16, &.{1}, G.dependents[0]);
    try testing.expectEqualSlices(u16, &.{2}, G.dependents[1]);
    try testing.expectEqual(@as(usize, 0), G.dependents[2].len);
}

test "ConflictGraph - EventWriter systems never conflict with each other; EventReader conflicts with WriteSingleton" {
    const WriterA = struct {
        pub fn run(_: access.EventWriter(SoundEvent)) !void {}
    };
    const WriterB = struct {
        pub fn run(_: access.EventWriter(SoundEvent)) !void {}
    };
    const Reader = struct {
        pub fn run(_: access.EventReader(SoundEvent)) void {}
    };
    const Clearer = struct {
        pub fn run(_: access.WriteSingleton(EventQueue(SoundEvent))) void {}
    };

    const G = ConflictGraph(TestWorld, void, .{ WriterA, WriterB, Reader, Clearer });
    try testing.expect(G.has_event_writers);
    // WriterA, WriterB, Reader are all roots; Clearer depends ONLY on Reader (index 2).
    try testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, G.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 0, 0, 1 }, &G.in_degrees);
    try testing.expectEqual(@as(usize, 0), G.dependents[0].len);
    try testing.expectEqual(@as(usize, 0), G.dependents[1].len);
    try testing.expectEqualSlices(u16, &.{3}, G.dependents[2]);
}

test "ConflictGraph - reflects stateful self, optional RunCtx, Commands, thread_affinity, and formatPlan" {
    const StatefulMain = struct {
        pub const thread_affinity = .main_thread;
        ticks: usize = 0,
        pub fn run(self: *@This(), ctx: SimCtx, _: *Commands(TestStores), _: access.Read(Pos)) !void {
            self.ticks += 1;
            _ = ctx;
        }
    };
    const StatelessNoCtx = struct {
        pub fn run(_: access.Read(Vel)) void {}
    };

    const G = ConflictGraph(TestWorld, SimCtx, .{ StatefulMain, StatelessNoCtx });
    try testing.expect(G.has_main_thread);
    try testing.expect(!G.all_main_thread);
    try testing.expect(G.has_commands);
    try testing.expect(G.system_meta[0].has_self);
    try testing.expect(!G.system_meta[0].self_is_const);
    try testing.expect(G.system_meta[0].returns_error);
    try testing.expectEqual(ThreadAffinity.main_thread, G.affinities[0]);
    try testing.expect(!G.system_meta[1].has_self);
    try testing.expect(!G.system_meta[1].returns_error);
    try testing.expectEqual(ThreadAffinity.any_thread, G.affinities[1]);

    const plan = comptime G.formatPlan();
    try testing.expect(std.mem.indexOf(u8, plan, "(main)") != null);
    try testing.expect(std.mem.indexOf(u8, plan, "(any)") != null);
}

test "ConflictGraph - diagnostics reject intra-system aliasing, missing stores, bad groups, bad Commands, and unknown params" {
    // 1. Write(Pos) + Read(Pos)
    const AliasDirect = struct {
        pub fn run(_: access.Write(Pos), _: access.Read(Pos)) void {}
    };
    const msg1 = comptime validateStageMessage(TestWorld, SimCtx, .{AliasDirect});
    try testing.expect(msg1 != null);
    try testing.expect(std.mem.indexOf(u8, msg1.?, "aliasing") != null);

    // 2. Write(Pos) + Group(.movers, .{ .pos = Read(Pos) })
    const AliasGroup = struct {
        pub fn run(_: access.Write(Pos), _: access.Group(.movers, .{ .pos = access.Read(Pos) })) void {}
    };
    const msg2 = comptime validateStageMessage(TestWorld, SimCtx, .{AliasGroup});
    try testing.expect(msg2 != null);
    try testing.expect(std.mem.indexOf(u8, msg2.?, "aliasing") != null);

    // 3. Duplicate Write(Pos) in same system
    const AliasDoubleWrite = struct {
        pub fn run(_: access.Write(Pos), _: access.Write(Pos)) void {}
    };
    const msg3 = comptime validateStageMessage(TestWorld, SimCtx, .{AliasDoubleWrite});
    try testing.expect(msg3 != null);
    try testing.expect(std.mem.indexOf(u8, msg3.?, "aliasing") != null);

    // 4. Unregistered component
    const MissingComp = struct {
        pub fn run(_: access.Read(Unregistered)) void {}
    };
    const msg4 = comptime validateStageMessage(TestWorld, SimCtx, .{MissingComp});
    try testing.expect(msg4 != null);
    try testing.expect(std.mem.indexOf(u8, msg4.?, "Unregistered") != null);

    // 5. Exclusive *World combined with Read(Pos) or Entities (both parameter orders)
    const ExclOverlap = struct {
        pub fn run(_: *TestWorld, _: access.Read(Pos)) void {}
    };
    const msg5 = comptime validateStageMessage(TestWorld, SimCtx, .{ExclOverlap});
    try testing.expect(msg5 != null);
    try testing.expect(std.mem.indexOf(u8, msg5.?, "aliasing") != null);

    const ExclEntitiesFirst = struct {
        pub fn run(_: *TestWorld, _: access.Entities) void {}
    };
    const msg5b = comptime validateStageMessage(TestWorld, SimCtx, .{ExclEntitiesFirst});
    try testing.expect(msg5b != null);
    try testing.expect(std.mem.indexOf(u8, msg5b.?, "aliasing") != null);

    const ExclEntitiesSecond = struct {
        pub fn run(_: access.Entities, _: *TestWorld) void {}
    };
    const msg5c = comptime validateStageMessage(TestWorld, SimCtx, .{ExclEntitiesSecond});
    try testing.expect(msg5c != null);
    try testing.expect(std.mem.indexOf(u8, msg5c.?, "aliasing") != null);

    // 6. Incompatible Commands subset
    const BadSub = struct {
        ghost: SparseSet(u64),
    };
    const BadCmdsSys = struct {
        pub fn run(_: *Commands(BadSub)) void {}
    };
    const msg6 = comptime validateStageMessage(TestWorld, SimCtx, .{BadCmdsSys});
    try testing.expect(msg6 != null);
    try testing.expect(std.mem.indexOf(u8, msg6.?, "ghost") != null);

    // 7. Unrecognized parameter type
    const UnknownParam = struct {
        pub fn run(_: u64) void {}
    };
    const msg7 = comptime validateStageMessage(TestWorld, SimCtx, .{UnknownParam});
    try testing.expect(msg7 != null);
    try testing.expect(std.mem.indexOf(u8, msg7.?, "unrecognized") != null);

    // 8. Two Read(Pos) in same system is ALLOWED (const borrows do not alias mutably)
    const DualRead = struct {
        pub fn run(_: access.Read(Pos), _: access.Read(Pos)) void {}
    };
    try testing.expect((comptime validateStageMessage(TestWorld, SimCtx, .{DualRead})) == null);
}

test "ConflictGraph - Entities adds zero non-exclusive edges, preserves is_read_only, and serializes with exclusive *World" {
    const SysA = struct {
        pub fn run(_: access.Entities, _: access.Read(Pos)) void {}
    };
    const SysB = struct {
        pub fn run(_: access.Entities, _: access.Write(Health), _: *Commands(TestStores)) void {}
    };
    const SysC = struct {
        pub fn run(_: access.Entities, _: access.EventWriter(SoundEvent)) !void {}
    };

    const GParallel = ConflictGraph(TestWorld, void, .{ SysA, SysB, SysC });
    try testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, GParallel.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 0, 0 }, &GParallel.in_degrees);
    try testing.expect(!GParallel.is_read_only);

    // Read-only stage with Entities remains strictly read-only
    const GReadOnly = ConflictGraph(TestWorld, void, .{SysA});
    try testing.expect(GReadOnly.is_read_only);

    // Exclusive *World still serializes against Entities-only systems
    const SysEntOnly = struct {
        pub fn run(_: access.Entities) void {}
    };
    const SysExcl = struct {
        pub fn run(_: *TestWorld) void {}
    };
    const GExcl = ConflictGraph(TestWorld, void, .{ SysEntOnly, SysExcl, SysEntOnly });
    try testing.expectEqualSlices(u16, &.{0}, GExcl.roots);
    try testing.expectEqualSlices(u16, &.{ 0, 1, 1 }, &GExcl.in_degrees);
    try testing.expectEqualSlices(u16, &.{1}, GExcl.dependents[0]);
    try testing.expectEqualSlices(u16, &.{2}, GExcl.dependents[1]);
}
