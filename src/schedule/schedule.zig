//! Multi-stage `Schedule(World, RunCtx, Stages)` with stateful system lifecycle,
//! per-system `Commands` & `EventWriter` staging buffers, deterministic
//! declaration-order inter-stage sync points, and dual `runSingleThreaded` /
//! `runMultiThreaded` execution backends.
const std = @import("std");
const access = @import("access.zig");
const cg = @import("conflict_graph.zig");
const executor = @import("executor.zig");
const EventQueue = @import("../event/event_queue.zig").EventQueue;
const log = @import("../log.zig");

/// Declare a named execution stage containing an ordered list of system structs.
///
/// Example:
/// ```zig
/// const SimSchedule = ecs.Schedule(MyWorld, SimCtx, .{
///     ecs.stage(.spawn, .{ SpawnSystem }),
///     ecs.stage(.sim, .{ MoveSystem, CollideSystem }),
/// });
/// ```
pub fn stage(comptime name: anytype, comptime systems: anytype) type {
    const resolved_name = comptime resolveStageName(name);
    const resolved_systems = comptime cg.normalizeSystemTypes(systems);
    return struct {
        pub const is_stage = true;
        pub const stage_name: []const u8 = resolved_name;
        pub const system_types: []const type = resolved_systems;
    };
}

fn resolveStageName(comptime name: anytype) []const u8 {
    const T = @TypeOf(name);
    if (@typeInfo(T) == .enum_literal) {
        return @tagName(name);
    }
    if (T == []const u8) return name;
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .one) {
        const child_info = @typeInfo(info.pointer.child);
        if (child_info == .array and child_info.array.child == u8) {
            return name;
        }
    }
    @compileError("stage name must be an enum literal (e.g. .sim) or string literal");
}

fn normalizeStageTypes(comptime Stages: anytype) []const type {
    const T = @TypeOf(Stages);
    const info = @typeInfo(T);
    if (info == .pointer and info.pointer.size == .slice and info.pointer.child == type) {
        for (Stages) |S| validateStageType(S);
        return Stages;
    }
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("Schedule expects Stages as a tuple of ecs.stage(...) declarations");
    }
    const fnames = info.@"struct".field_names;
    if (fnames.len == 0) return &.{};
    var out: [fnames.len]type = undefined;
    inline for (fnames, 0..) |fname, i| {
        const val = @field(Stages, fname);
        if (@TypeOf(val) != type) {
            @compileError("Schedule stage entries must be ecs.stage(...) types");
        }
        validateStageType(val);
        out[i] = val;
    }
    const frozen = out;
    return &frozen;
}

fn validateStageType(comptime S: type) void {
    const ok = switch (@typeInfo(S)) {
        .@"struct" => @hasDecl(S, "is_stage") and S.is_stage and @hasDecl(S, "stage_name") and @hasDecl(S, "system_types"),
        else => false,
    };
    if (!ok) {
        @compileError("Schedule stage entry '" ++ @typeName(S) ++ "' must be created with ecs.stage(name, systems)");
    }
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

fn initSystemInstance(comptime System: type, allocator: std.mem.Allocator) anyerror!System {
    if (comptime @hasDecl(System, "init")) {
        const fn_info = @typeInfo(@TypeOf(System.init)).@"fn";
        const ret_is_err = @typeInfo(fn_info.return_type.?) == .error_union;
        if (comptime fn_info.param_types.len == 0) {
            return if (comptime ret_is_err) try System.init() else System.init();
        } else if (comptime fn_info.param_types.len == 1) {
            return if (comptime ret_is_err) try System.init(allocator) else System.init(allocator);
        } else {
            @compileError("System '" ++ @typeName(System) ++ "': unsupported init signature; expected init() or init(Allocator)");
        }
    }
    if (comptime canDefaultInit(System)) {
        return .{};
    }
    @compileError("System '" ++ @typeName(System) ++ "' has fields without defaults and declares no `init` function");
}

fn deinitSystemInstance(comptime System: type, sys: *System, allocator: std.mem.Allocator) void {
    if (comptime @hasDecl(System, "deinit")) {
        const fn_info = @typeInfo(@TypeOf(System.deinit)).@"fn";
        if (comptime fn_info.param_types.len == 1) {
            sys.deinit();
        } else if (comptime fn_info.param_types.len == 2) {
            sys.deinit(allocator);
        } else {
            @compileError("System '" ++ @typeName(System) ++ "': unsupported deinit signature; expected deinit(*@This()) or deinit(*@This(), Allocator)");
        }
    }
}

fn ParamBuffersType(comptime params: []const cg.ParamInfo) type {
    comptime {
        var ts: [params.len]type = undefined;
        for (params, 0..) |p, i| {
            ts[i] = switch (p.kind) {
                .commands => @typeInfo(p.param_type).pointer.child,
                .event_writer => EventQueue(p.param_type.Elem),
                else => void,
            };
        }
        return @Tuple(&ts);
    }
}

fn SystemStorage(comptime meta: cg.SystemMeta) type {
    const Buffers = ParamBuffersType(meta.params);
    const System = meta.system_type;

    return struct {
        const Self = @This();

        sys: System,
        buffers: Buffers,

        pub fn init(allocator: std.mem.Allocator) anyerror!Self {
            var buffers: Buffers = undefined;
            inline for (meta.params, 0..) |p, pi| {
                switch (p.kind) {
                    .commands => {
                        const CmdsType = @typeInfo(p.param_type).pointer.child;
                        buffers[pi] = CmdsType.init(allocator, null);
                    },
                    .event_writer => {
                        buffers[pi] = .empty;
                    },
                    else => {
                        buffers[pi] = {};
                    },
                }
            }
            const sys = try initSystemInstance(System, allocator);
            return .{
                .sys = sys,
                .buffers = buffers,
            };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            deinitSystemInstance(System, &self.sys, allocator);
            inline for (meta.params, 0..) |p, pi| {
                switch (p.kind) {
                    .commands, .event_writer => self.buffers[pi].deinit(allocator),
                    else => {},
                }
            }
        }

        pub fn clearStagingBuffers(self: *Self) void {
            inline for (meta.params, 0..) |p, pi| {
                switch (p.kind) {
                    .commands, .event_writer => self.buffers[pi].clearRetainingCapacity(),
                    else => {},
                }
            }
        }
    };
}

fn StageStorage(comptime Graph: type) type {
    const N = Graph.system_count;
    const TupleType = comptime blk: {
        var ts: [N]type = undefined;
        for (0..N) |i| {
            ts[i] = SystemStorage(Graph.system_meta[i]);
        }
        break :blk @Tuple(&ts);
    };

    return struct {
        const Self = @This();
        systems: TupleType,

        pub fn init(allocator: std.mem.Allocator) anyerror!Self {
            var result: Self = undefined;
            var initialized: usize = 0;
            errdefer {
                inline for (0..N) |i| {
                    if (i < initialized) {
                        result.systems[i].deinit(allocator);
                    }
                }
            }
            inline for (0..N) |i| {
                const SysStore = SystemStorage(Graph.system_meta[i]);
                result.systems[i] = try SysStore.init(allocator);
                initialized += 1;
            }
            return result;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            inline for (0..N) |i| {
                self.systems[i].deinit(allocator);
            }
        }

        pub fn clearAllStagingBuffers(self: *Self) void {
            inline for (0..N) |i| {
                self.systems[i].clearStagingBuffers();
            }
        }
    };
}

fn firstExclusiveAfter(comptime Graph: type, comptime start_idx: usize) usize {
    comptime {
        for (start_idx..Graph.system_count) |i| {
            if (Graph.system_meta[i].is_exclusive) return i;
        }
        return Graph.system_count;
    }
}

fn hasCommandsInRange(comptime Graph: type, comptime start_idx: usize, comptime end_idx: usize) bool {
    comptime {
        for (start_idx..end_idx) |i| {
            if (Graph.system_meta[i].uses_commands) return true;
        }
        return false;
    }
}

/// Comptime-verified multi-stage ECS schedule over `World` and `RunCtx`.
///
/// Stages execute sequentially. Within each stage, `ConflictGraph` determines
/// legal concurrency, and after each stage a deterministic sync point commits
/// atomic entity reservations, flushes per-system `Commands` in declaration
/// order, and merges per-system `EventWriter` buffers in declaration order.
///
/// Note on entity ID ordering: command flush order and event merge order are
/// strictly deterministic in system declaration order, whereas `EntityRef` IDs
/// reserved concurrently via `Commands.spawn()` across parallel systems under
/// `runMultiThreaded` reflect thread arrival order at the shared lock-free
/// `EntityReserver`. Place spawning systems in separate stages (or run
/// single-threaded) when bit-identical numeric entity IDs are required.
pub fn Schedule(
    comptime World: type,
    comptime RunCtx: type,
    comptime Stages: anytype,
) type {
    const stage_types = comptime normalizeStageTypes(Stages);
    const num_stages = stage_types.len;
    const store_names = @typeInfo(World.StoresType).@"struct".field_names;

    const graphs = comptime blk: {
        var total_quota: u64 = 10_000 + @as(u64, num_stages + 1) * @as(u64, store_names.len + 1) * 500;
        for (stage_types) |ST| {
            total_quota += cg.stageBranchQuota(ST.system_types.len, store_names.len);
        }
        @setEvalBranchQuota(@intCast(@min(total_quota, std.math.maxInt(u32))));
        var gs: [num_stages]type = undefined;
        for (stage_types, 0..) |ST, s| {
            gs[s] = cg.ConflictGraph(World, RunCtx, ST.system_types);
        }
        break :blk gs;
    };

    const read_only = comptime blk: {
        for (graphs) |G| {
            if (!G.is_read_only) break :blk false;
        }
        break :blk true;
    };

    const WorldPtr = if (read_only) *const World else *World;

    const AllStagesStorage = comptime blk: {
        var ts: [num_stages]type = undefined;
        for (graphs, 0..) |G, s| {
            ts[s] = StageStorage(G);
        }
        break :blk @Tuple(&ts);
    };

    return struct {
        const Self = @This();
        pub const WorldType = World;
        pub const RunCtxType = RunCtx;
        pub const stage_count: usize = num_stages;
        pub const is_read_only: bool = read_only;

        allocator: std.mem.Allocator,
        stages: AllStagesStorage,

        /// Comptime `ConflictGraph` type for stage `stage_idx`.
        pub fn StageGraph(comptime stage_idx: usize) type {
            return graphs[stage_idx];
        }

        /// Declared name of stage `stage_idx`.
        pub fn stageName(comptime stage_idx: usize) []const u8 {
            return stage_types[stage_idx].stage_name;
        }

        /// Comptime-formatted execution plan covering every stage and dependency edge.
        pub fn formatPlan() []const u8 {
            return comptime blk: {
                if (num_stages == 0) break :blk "(empty schedule)\n";
                var total_quota: u64 = 10_000;
                for (graphs) |G| {
                    const n64: u64 = G.system_count + 1;
                    total_quota += n64 * (n64 + 1) * 2000;
                }
                @setEvalBranchQuota(@intCast(@min(total_quota, std.math.maxInt(u32))));
                var out: []const u8 = "";
                for (0..num_stages) |s| {
                    out = out ++ "Stage '" ++ stage_types[s].stage_name ++ "':\n";
                    out = out ++ graphs[s].formatPlan();
                }
                break :blk out;
            };
        }

        /// Initialize all stateful systems and per-system command/event staging buffers.
        pub fn init(allocator: std.mem.Allocator) anyerror!Self {
            var stage_storage: AllStagesStorage = undefined;
            var initialized: usize = 0;
            errdefer {
                inline for (0..num_stages) |s| {
                    if (s < initialized) {
                        stage_storage[s].deinit(allocator);
                    }
                }
            }
            inline for (0..num_stages) |s| {
                const SStore = StageStorage(graphs[s]);
                stage_storage[s] = try SStore.init(allocator);
                initialized += 1;
            }
            log.info(.schedule, "Schedule.init: {d} stages (read_only={})", .{ num_stages, read_only });
            if (log.isEnabled(.debug, .schedule)) {
                log.debug(.schedule, "Schedule plan:\n{s}", .{formatPlan()});
            }
            return .{
                .allocator = allocator,
                .stages = stage_storage,
            };
        }

        /// Release all stateful system resources and per-system staging buffers.
        pub fn deinit(self: *Self) void {
            log.info(.schedule, "Schedule.deinit: {d} stages", .{num_stages});
            inline for (0..num_stages) |s| {
                self.stages[s].deinit(self.allocator);
            }
        }

        /// Execute every stage sequentially on the calling thread with zero
        /// threads, zero atomics, and no `std.Io` dependency.
        pub fn runSingleThreaded(self: *Self, world: WorldPtr, ctx: RunCtx) anyerror!void {
            inline for (0..num_stages) |s| {
                try self.runStage(s, world, ctx, null);
            }
        }

        /// Execute every stage sequentially, dispatching each stage's comptime
        /// `ConflictGraph` concurrently over `io` via `TaskDagRunner`.
        ///
        /// Inter-stage `Commands` flushes and `EventWriter` merges run in strict
        /// system declaration order. When multiple non-conflicting systems in the
        /// same stage call `Commands.spawn()` concurrently, each receives a unique
        /// valid `EntityRef`, but the numeric IDs depend on thread arrival order.
        pub fn runMultiThreaded(self: *Self, world: WorldPtr, ctx: RunCtx, io: std.Io) anyerror!void {
            inline for (0..num_stages) |s| {
                try self.runStage(s, world, ctx, io);
            }
        }

        fn runStage(
            self: *Self,
            comptime s: usize,
            world: WorldPtr,
            ctx: RunCtx,
            maybe_io: ?std.Io,
        ) anyerror!void {
            const Graph = graphs[s];
            const sname_stage = stage_types[s].stage_name;
            if (comptime Graph.system_count == 0) {
                log.trace(.schedule, "Schedule.stage(.{s}): empty, skipped", .{sname_stage});
                return;
            }

            log.debug(.schedule, "Schedule.stage(.{s}): start ({d} systems, {s})", .{
                sname_stage,
                Graph.system_count,
                if (maybe_io != null) "MT" else "ST",
            });

            const SStore = StageStorage(Graph);
            const stage_store: *SStore = &self.stages[s];

            const StageEnv = struct {
                world: WorldPtr,
                ctx: RunCtx,
                allocator: std.mem.Allocator,
                stage_store: *SStore,

                fn bindCommandsRange(
                    st: *SStore,
                    w: WorldPtr,
                    comptime start_idx: usize,
                    comptime end_idx: usize,
                ) void {
                    if (comptime !read_only and hasCommandsInRange(Graph, start_idx, end_idx)) {
                        log.trace(.schedule, "Schedule.stage(.{s}): bindCommandsRange [{d}..{d})", .{
                            sname_stage,
                            start_idx,
                            end_idx,
                        });
                        const r = w.reserver();
                        inline for (start_idx..end_idx) |i| {
                            const meta = Graph.system_meta[i];
                            if (comptime meta.uses_commands) {
                                const sys_store = &st.systems[i];
                                inline for (meta.params, 0..) |p, pi| {
                                    if (comptime p.kind == .commands) {
                                        sys_store.buffers[pi].bindReserver(r);
                                    }
                                }
                            }
                        }
                    }
                }

                fn dispatch(comptime i: usize, env: *@This()) anyerror!void {
                    const meta = Graph.system_meta[i];
                    const System = meta.system_type;
                    const sys_store = &env.stage_store.systems[i];

                    // Exclusive *World system is a full barrier; commit any earlier
                    // reservations in this stage so createEntity/destroyEntity work safely.
                    if (comptime !read_only and meta.is_exclusive) {
                        log.debug(.schedule, "Schedule.stage(.{s}): exclusive barrier before [{d}] {s}, committing reservations", .{
                            sname_stage,
                            i,
                            @typeName(System),
                        });
                        try env.world.commitReservations();
                    }

                    log.debug(.schedule, "Schedule.stage(.{s}): dispatch [{d}] {s} (exclusive={})", .{
                        sname_stage,
                        i,
                        @typeName(System),
                        meta.is_exclusive,
                    });

                    var args: std.meta.ArgsTuple(@TypeOf(System.run)) = undefined;
                    inline for (meta.params, 0..) |p, pi| {
                        switch (p.kind) {
                            .self_mut => args[pi] = &sys_store.sys,
                            .self_const => args[pi] = &sys_store.sys,
                            .run_ctx => args[pi] = env.ctx,
                            .world_exclusive => args[pi] = env.world,
                            .commands => args[pi] = &sys_store.buffers[pi],
                            .read_store => {
                                const sname = store_names[p.store_idx];
                                args[pi] = p.param_type.init(&@field(env.world.stores, sname));
                            },
                            .write_store => {
                                const sname = store_names[p.store_idx];
                                args[pi] = p.param_type.init(&@field(env.world.stores, sname));
                            },
                            .read_singleton => {
                                const sname = store_names[p.store_idx];
                                args[pi] = p.param_type.init(&@field(env.world.stores, sname));
                            },
                            .write_singleton => {
                                const sname = store_names[p.store_idx];
                                args[pi] = p.param_type.init(&@field(env.world.stores, sname));
                            },
                            .entities => {
                                args[pi] = access.Entities.init(env.world.generations.items);
                            },
                            .group => {
                                args[pi] = p.param_type.fromWorld(env.world);
                            },
                            .event_reader => {
                                const sname = store_names[p.store_idx];
                                args[pi] = p.param_type.init(@field(env.world.stores, sname).get());
                            },
                            .event_writer => {
                                args[pi] = p.param_type.init(&sys_store.buffers[pi], env.allocator);
                            },
                        }
                    }

                    if (comptime meta.returns_error) {
                        try @call(.auto, System.run, args);
                    } else {
                        @call(.auto, System.run, args);
                    }
                    log.trace(.schedule, "Schedule.stage(.{s}): finished [{d}] {s}", .{
                        sname_stage,
                        i,
                        @typeName(System),
                    });

                    // Re-open reservations for any command-emitting systems following
                    // this exclusive barrier within the same stage.
                    if (comptime !read_only and meta.is_exclusive) {
                        const next_excl = comptime firstExclusiveAfter(Graph, i + 1);
                        bindCommandsRange(env.stage_store, env.world, i + 1, next_excl);
                    }
                }
            };

            const first_excl = comptime firstExclusiveAfter(Graph, 0);
            StageEnv.bindCommandsRange(stage_store, world, 0, first_excl);

            var env: StageEnv = .{
                .world = world,
                .ctx = ctx,
                .allocator = self.allocator,
                .stage_store = stage_store,
            };

            const exec_res = if (maybe_io) |io|
                executor.TaskDagRunner.run(Graph, &env, io, StageEnv.dispatch)
            else
                executor.SingleThreadRunner.run(Graph, &env, StageEnv.dispatch);

            if (exec_res) |_| {} else |err| {
                log.warn(.schedule, "Schedule.stage(.{s}): aborted with error.{t}; running error cleanup", .{
                    sname_stage,
                    err,
                });
                cleanupStageOnError(Graph, stage_store, world);
                return err;
            }

            // Deterministic declaration-order inter-stage sync point.
            if (comptime !read_only and (Graph.has_commands or Graph.has_event_writers)) {
                errdefer cleanupStageOnError(Graph, stage_store, world);

                if (comptime Graph.has_commands) {
                    try world.commitReservations();
                }

                inline for (0..Graph.system_count) |i| {
                    const meta = Graph.system_meta[i];
                    if (comptime meta.uses_commands or meta.uses_event_writer) {
                        const sys_store = &stage_store.systems[i];
                        inline for (meta.params, 0..) |p, pi| {
                            if (comptime p.kind == .commands) {
                                const cmds_buf = &sys_store.buffers[pi];
                                if (!cmds_buf.isEmpty()) {
                                    log.debug(.schedule, "Schedule.stage(.{s}): flushing {d} commands from [{d}] {s}", .{
                                        sname_stage,
                                        cmds_buf.len(),
                                        i,
                                        @typeName(meta.system_type),
                                    });
                                }
                                try world.flushCommands(cmds_buf);
                            } else if (comptime p.kind == .event_writer) {
                                const staging = &sys_store.buffers[pi];
                                if (!staging.isEmpty()) {
                                    const target_name = store_names[p.store_idx];
                                    const count = staging.len();
                                    try @field(world.stores, target_name).getMut().appendSlice(world.allocator, staging.items());
                                    staging.clearRetainingCapacity();
                                    log.debug(.schedule, "Schedule.stage(.{s}): merged {d} events from [{d}] {s} into .{s} (queue_len={d})", .{
                                        sname_stage,
                                        count,
                                        i,
                                        @typeName(meta.system_type),
                                        target_name,
                                        @field(world.stores, target_name).get().len(),
                                    });
                                }
                            }
                        }
                    }
                }
            }

            log.debug(.schedule, "Schedule.stage(.{s}): complete", .{sname_stage});
        }

        fn cleanupStageOnError(
            comptime Graph: type,
            stage_store: *StageStorage(Graph),
            world: WorldPtr,
        ) void {
            stage_store.clearAllStagingBuffers();
            if (comptime !read_only) {
                world.commitReservations() catch |commit_err| {
                    log.err(.schedule, "Schedule.cleanupStageOnError: commitReservations failed with error.{t}", .{commit_err});
                };
            }
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const SparseSet = @import("../store/sparse_set.zig").SparseSet;
const Singleton = @import("../store/singleton.zig").Singleton;
const FullOwning = @import("../group/group.zig").FullOwning;
const world_mod = @import("../world.zig");
const Commands = @import("../command/commands.zig").Commands;

const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };
const Health = struct { hp: i32 };
const Score = struct { total: i32 = 0 };
const SoundEvent = struct { id: u32 };

const SimStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    health: SparseSet(Health),
    score: Singleton(Score),
    sounds: Singleton(EventQueue(SoundEvent)),
};

const SimGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
};

const SimWorld = world_mod.World(.{
    .stores = SimStores,
    .groups = SimGroups,
});

const SimCtx = struct {
    dt: f32,
};

test "Schedule - cross-stage Commands spawn packs FullOwning group and matches single vs multi-threaded" {
    const SpawnSystem = struct {
        spawned: bool = false,
        pub fn run(self: *@This(), cmds: *Commands(SimStores)) !void {
            if (self.spawned) return;
            self.spawned = true;
            for (0..4) |i| {
                const e = try cmds.spawn();
                try cmds.add(e, .pos, .{ .x = @floatFromInt(i), .y = 0 });
                try cmds.add(e, .vel, .{ .dx = 10, .dy = 20 });
                try cmds.add(e, .health, .{ .hp = 100 });
            }
        }
    };

    const MoveGroupSystem = struct {
        pub fn run(
            ctx: SimCtx,
            movers: access.Group(.movers, .{ .pos = access.Write(Pos), .vel = access.Read(Vel) }),
        ) void {
            const g = movers.slice();
            for (g.pos, g.vel) |*p, v| {
                p.x += v.dx * ctx.dt;
                p.y += v.dy * ctx.dt;
            }
        }
    };

    const DamageSystem = struct {
        pub fn run(health: access.Write(Health)) void {
            for (health.valuesMut()) |*h| {
                h.hp -= 5;
            }
        }
    };

    const TallySystem = struct {
        pub fn run(
            pos: access.Read(Pos),
            health: access.Read(Health),
            score: access.WriteSingleton(Score),
        ) void {
            var total: i32 = 0;
            for (pos.values()) |p| total += @intFromFloat(p.x);
            for (health.values()) |h| total += h.hp;
            score.getMut().total = total;
        }
    };

    const SimSchedule = Schedule(SimWorld, SimCtx, .{
        stage(.spawn, .{SpawnSystem}),
        stage(.update, .{ MoveGroupSystem, DamageSystem, TallySystem }),
    });

    const plan = comptime SimSchedule.formatPlan();
    try testing.expect(std.mem.indexOf(u8, plan, "Stage 'spawn'") != null);
    try testing.expect(std.mem.indexOf(u8, plan, "Stage 'update'") != null);
    try testing.expect(!SimSchedule.is_read_only);

    // Run 1: Single-threaded
    var world_st = SimWorld.init(testing.allocator);
    defer world_st.deinit();
    var sched_st = try SimSchedule.init(testing.allocator);
    defer sched_st.deinit();

    for (0..3) |_| {
        try sched_st.runSingleThreaded(&world_st, .{ .dt = 0.5 });
    }

    // Run 2: Multi-threaded
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    var world_mt = SimWorld.init(testing.allocator);
    defer world_mt.deinit();
    var sched_mt = try SimSchedule.init(testing.allocator);
    defer sched_mt.deinit();

    for (0..3) |_| {
        try sched_mt.runMultiThreaded(&world_mt, .{ .dt = 0.5 }, io);
    }

    // Both worlds must match identically and have packed group of 4 entities
    try testing.expectEqual(@as(usize, 4), world_st.groupView(.movers).size());
    try testing.expectEqual(@as(usize, 4), world_mt.groupView(.movers).size());
    try testing.expectEqual(world_st.stores.score.get().total, world_mt.stores.score.get().total);
    // Expected: 4 entities, pos.x = (0+15)+(1+15)+(2+15)+(3+15) = 66, health = 4 * 85 = 340 => 406
    try testing.expectEqual(@as(i32, 406), world_st.stores.score.get().total);
}

test "Schedule - parallel EventWriter emissions merge in deterministic declaration order" {
    const EmitA = struct {
        pub fn run(w: access.EventWriter(SoundEvent)) !void {
            try w.push(.{ .id = 1 });
            try w.push(.{ .id = 2 });
        }
    };
    const EmitB = struct {
        pub fn run(w: access.EventWriter(SoundEvent)) !void {
            try w.push(.{ .id = 3 });
            try w.push(.{ .id = 4 });
        }
    };
    const Consume = struct {
        pub fn run(r: access.EventReader(SoundEvent), score: access.WriteSingleton(Score)) void {
            var acc: i32 = 0;
            for (r.items()) |ev| {
                acc = acc * 10 + @as(i32, @intCast(ev.id));
            }
            score.getMut().total = acc;
        }
    };
    const Clear = struct {
        pub fn run(q: access.WriteSingleton(EventQueue(SoundEvent))) void {
            q.getMut().clearRetainingCapacity();
        }
    };

    const EventSchedule = Schedule(SimWorld, void, .{
        stage(.emit, .{ EmitA, EmitB }),
        stage(.consume, .{ Consume, Clear }),
    });

    // Verify EmitA and EmitB have zero conflict edges between them
    const EmitG = EventSchedule.StageGraph(0);
    try testing.expectEqualSlices(u16, &.{ 0, 1 }, EmitG.roots);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    var world_st = SimWorld.init(testing.allocator);
    defer world_st.deinit();
    var sched_st = try EventSchedule.init(testing.allocator);
    defer sched_st.deinit();

    var world_mt = SimWorld.init(testing.allocator);
    defer world_mt.deinit();
    var sched_mt = try EventSchedule.init(testing.allocator);
    defer sched_mt.deinit();

    for (0..10) |_| {
        try sched_st.runSingleThreaded(&world_st, {});
        try sched_mt.runMultiThreaded(&world_mt, {}, io);
        // [1, 2, 3, 4] encoded positionally => 1234 in BOTH ST and MT!
        try testing.expectEqual(@as(i32, 1234), world_st.stores.score.get().total);
        try testing.expectEqual(@as(i32, 1234), world_mt.stores.score.get().total);
        try testing.expect(world_st.stores.sounds.get().isEmpty());
        try testing.expect(world_mt.stores.sounds.get().isEmpty());
    }
}

test "Schedule - stateful system init/deinit, main_thread affinity, exclusive *World + Commands, and read-only RenderSchedule" {
    const StatefulBuffer = struct {
        pub const thread_affinity = .main_thread;
        log: std.ArrayList(u32),
        expected_tid: std.Thread.Id,

        pub fn init() @This() {
            return .{
                .log = .empty,
                .expected_tid = std.Thread.getCurrentId(),
            };
        }

        pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            self.log.deinit(alloc);
        }

        pub fn run(self: *@This(), pos: access.Read(Pos)) !void {
            if (std.Thread.getCurrentId() != self.expected_tid) return error.WrongThread;
            try self.log.append(testing.allocator, @intCast(pos.count()));
        }
    };

    const CmdSpawnerBefore = struct {
        pub fn run(cmds: *Commands(SimStores)) !void {
            const e = try cmds.spawn();
            try cmds.add(e, .pos, .{ .x = 1, .y = 1 });
        }
    };

    const ExclusiveSpawner = struct {
        pub fn run(world: *SimWorld) !void {
            const e = try world.createEntity();
            try world.addComponent(e, .pos, .{ .x = 2, .y = 2 });
        }
    };

    const CmdSpawnerAfter = struct {
        pub fn run(cmds: *Commands(SimStores)) !void {
            const e = try cmds.spawn();
            try cmds.add(e, .pos, .{ .x = 3, .y = 3 });
        }
    };

    const MixedSchedule = Schedule(SimWorld, void, .{
        stage(.mixed, .{ CmdSpawnerBefore, ExclusiveSpawner, CmdSpawnerAfter, StatefulBuffer }),
    });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    var world = SimWorld.init(testing.allocator);
    defer world.deinit();
    var sched = try MixedSchedule.init(testing.allocator);
    defer sched.deinit();

    try sched.runMultiThreaded(&world, {}, io);
    try testing.expectEqual(@as(usize, 3), world.stores.pos.count());

    // Separate strictly read-only RenderSchedule binds to `*const SimWorld`!
    const RenderCtx = struct { drawn: *usize };
    const DrawSystem = struct {
        pub fn run(ctx: RenderCtx, pos: access.Read(Pos)) void {
            ctx.drawn.* = pos.count();
        }
    };
    const RenderSchedule = Schedule(SimWorld, RenderCtx, .{
        stage(.render, .{DrawSystem}),
    });
    try testing.expect(RenderSchedule.is_read_only);

    var render_sched = try RenderSchedule.init(testing.allocator);
    defer render_sched.deinit();

    var drawn: usize = 0;
    const const_world: *const SimWorld = &world;
    try render_sched.runSingleThreaded(const_world, .{ .drawn = &drawn });
    try testing.expectEqual(@as(usize, 3), drawn);
}

test "Schedule - stage error aborts command flush and event merge cleanly without corrupting World" {
    const EmitAndSpawn = struct {
        pub fn run(cmds: *Commands(SimStores), w: access.EventWriter(SoundEvent)) !void {
            const e = try cmds.spawn();
            try cmds.add(e, .pos, .{ .x = 99, .y = 99 });
            try w.push(.{ .id = 777 });
        }
    };
    const FailingSystem = struct {
        pub fn run() !void {
            return error.StageAborted;
        }
    };

    const FailSchedule = Schedule(SimWorld, void, .{
        stage(.failing, .{ EmitAndSpawn, FailingSystem }),
    });

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    var world = SimWorld.init(testing.allocator);
    defer world.deinit();
    var sched = try FailSchedule.init(testing.allocator);
    defer sched.deinit();

    try testing.expectError(error.StageAborted, sched.runMultiThreaded(&world, {}, io));
    // Commands and events must NOT have been applied, and world.reservations_active must be reset!
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expect(world.stores.sounds.get().isEmpty());
    try testing.expect(!world.reservations_active);

    // World remains completely usable after aborted stage
    const fresh = try world.createEntity();
    try world.addComponent(fresh, .pos, .{ .x = 1, .y = 2 });
    try testing.expectEqual(@as(usize, 1), world.stores.pos.count());
}

test "Schedule - stateful init(allocator) and errdefer rollback leak nothing, staging buffers reuse capacity" {
    const OwnedBufSystem = struct {
        buf: []u8,
        runs: usize = 0,

        pub fn init(alloc: std.mem.Allocator) !@This() {
            return .{ .buf = try alloc.alloc(u8, 64) };
        }

        pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            alloc.free(self.buf);
        }

        pub fn run(self: *@This(), w: access.EventWriter(SoundEvent)) !void {
            self.runs += 1;
            try w.push(.{ .id = @intCast(self.runs) });
        }
    };

    const FailInitSystem = struct {
        pub fn init(_: std.mem.Allocator) !@This() {
            return error.InitFailed;
        }
        pub fn run() void {}
    };

    // Errdefer rollback when second system fails to init must free first system's allocation
    const RollbackSchedule = Schedule(SimWorld, void, .{
        stage(.s, .{ OwnedBufSystem, FailInitSystem }),
    });
    try testing.expectError(error.InitFailed, RollbackSchedule.init(testing.allocator));

    // Repeated ticks reuse EventWriter staging capacity cleanly
    const ReuseSchedule = Schedule(SimWorld, void, .{
        stage(.s, .{OwnedBufSystem}),
    });
    var world = SimWorld.init(testing.allocator);
    defer world.deinit();
    var sched = try ReuseSchedule.init(testing.allocator);
    defer sched.deinit();

    var cap_after_first: usize = 0;
    for (0..6) |tick| {
        try sched.runSingleThreaded(&world, {});
        const staging_cap = sched.stages.@"0".systems.@"0".buffers.@"1".capacity();
        if (tick == 0) {
            cap_after_first = staging_cap;
            try testing.expect(cap_after_first > 0);
        } else {
            try testing.expectEqual(cap_after_first, staging_cap);
        }
    }
    try testing.expectEqual(@as(usize, 6), world.stores.sounds.get().len());
}

test "Schedule - Entities view enables DeathSystem, safe Target deref across recycles, and read-only RenderSchedule" {
    const Target = struct { ref: world_mod.EntityRef };
    const Observed = struct { live_sum: i32 = 0, stale_hits: usize = 0 };

    const CombatStores = struct {
        pos: SparseSet(Pos),
        health: SparseSet(Health),
        target: SparseSet(Target),
        observed: Singleton(Observed),
    };
    const CombatWorld = world_mod.World(.{ .stores = CombatStores });

    const DeathSystem = struct {
        pub fn run(
            entities: access.Entities,
            health: access.Read(Health),
            cmds: *Commands(world_mod.Empty),
        ) !void {
            for (health.entities(), health.values()) |eid, h| {
                if (h.hp <= 0) {
                    try cmds.destroy(entities.ref(eid).?);
                }
            }
        }
    };

    const TargetTrackerSystem = struct {
        pub fn run(
            entities: access.Entities,
            targets: access.Read(Target),
            pos: access.Read(Pos),
            observed: access.WriteSingleton(Observed),
        ) void {
            observed.getMut().* = .{};
            for (targets.values()) |t| {
                if (entities.deref(t.ref)) |tid| {
                    if (pos.get(tid)) |p| {
                        observed.getMut().live_sum += @intFromFloat(p.x);
                    }
                } else {
                    observed.getMut().stale_hits += 1;
                }
            }
        }
    };

    const CombatSchedule = Schedule(CombatWorld, void, .{
        stage(.reap, .{DeathSystem}),
        stage(.track, .{TargetTrackerSystem}),
    });

    const RenderCtx = struct { alive_targets: *usize };
    const RenderInspectSystem = struct {
        pub fn run(
            ctx: RenderCtx,
            entities: access.Entities,
            targets: access.Read(Target),
        ) void {
            var count: usize = 0;
            for (targets.values()) |t| {
                if (entities.isAlive(t.ref)) count += 1;
            }
            ctx.alive_targets.* = count;
        }
    };
    const RenderSchedule = Schedule(CombatWorld, RenderCtx, .{
        stage(.render, .{RenderInspectSystem}),
    });
    try testing.expect(RenderSchedule.is_read_only);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    for ([_]?std.Io{ null, io }) |maybe_io| {
        var world = CombatWorld.init(testing.allocator);
        defer world.deinit();
        var combat_sched = try CombatSchedule.init(testing.allocator);
        defer combat_sched.deinit();
        var render_sched = try RenderSchedule.init(testing.allocator);
        defer render_sched.deinit();

        const alive_target = try world.createEntity();
        try world.addComponent(alive_target, .pos, .{ .x = 10, .y = 0 });
        try world.addComponent(alive_target, .health, .{ .hp = 50 });

        const doomed_target = try world.createEntity();
        try world.addComponent(doomed_target, .pos, .{ .x = 999, .y = 0 });
        try world.addComponent(doomed_target, .health, .{ .hp = 0 });

        const turret1 = try world.createEntity();
        try world.addComponent(turret1, .target, .{ .ref = alive_target });

        const turret2 = try world.createEntity();
        try world.addComponent(turret2, .target, .{ .ref = doomed_target });

        // Tick 1: reap stage destroys doomed_target; track stage sees alive_target only
        if (maybe_io) |run_io| {
            try combat_sched.runMultiThreaded(&world, {}, run_io);
        } else {
            try combat_sched.runSingleThreaded(&world, {});
        }
        try testing.expect(world.isAlive(alive_target));
        try testing.expect(!world.isAlive(doomed_target));
        try testing.expectEqual(@as(i32, 10), world.stores.observed.get().live_sum);
        try testing.expectEqual(@as(usize, 1), world.stores.observed.get().stale_hits);

        // Recycle doomed_target's slot with a new entity at x = 500; turret2 MUST still see stale!
        const recycled = try world.createEntity();
        try testing.expectEqual(doomed_target.id, recycled.id);
        try world.addComponent(recycled, .pos, .{ .x = 500, .y = 0 });

        if (maybe_io) |run_io| {
            try combat_sched.runMultiThreaded(&world, {}, run_io);
        } else {
            try combat_sched.runSingleThreaded(&world, {});
        }
        try testing.expectEqual(@as(i32, 10), world.stores.observed.get().live_sum);
        try testing.expectEqual(@as(usize, 1), world.stores.observed.get().stale_hits);

        // Read-only RenderSchedule using Entities runs against *const CombatWorld
        var alive_targets: usize = 0;
        const const_world: *const CombatWorld = &world;
        try render_sched.runSingleThreaded(const_world, .{ .alive_targets = &alive_targets });
        try testing.expectEqual(@as(usize, 1), alive_targets);
    }
}

test "Schedule - 6-stage 16-store 12-system schedule compiles and runs without caller @setEvalBranchQuota" {
    const PrevPos = struct { x: f32, y: f32 };
    const Paddle = struct { side: u8 };
    const Ball = struct { speed: f32 };
    const Spark = struct { ttl: f32 };
    const Trail = struct { alpha: f32 };
    const TagA = struct {};
    const TagB = struct {};
    const TagC = struct {};
    const MatchState = struct { ticks: u32 = 0, hits: u32 = 0, goals: u32 = 0 };
    const InputBuf = struct { dy: f32 = 0 };
    const HitEvent = struct { x: f32 };
    const BounceEvent = struct { y: f32 };
    const GoalEvent = struct { side: u8 };

    const LargeStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        prev_pos: SparseSet(PrevPos),
        paddle: SparseSet(Paddle),
        ball: SparseSet(Ball),
        spark: SparseSet(Spark),
        trail: SparseSet(Trail),
        health: SparseSet(Health),
        tag_a: SparseSet(TagA),
        tag_b: SparseSet(TagB),
        tag_c: SparseSet(TagC),
        match_state: Singleton(MatchState),
        input: Singleton(InputBuf),
        hit_events: Singleton(EventQueue(HitEvent)),
        bounce_events: Singleton(EventQueue(BounceEvent)),
        goal_events: Singleton(EventQueue(GoalEvent)),
    };
    const LargeGroups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    const LargeWorld = world_mod.World(.{ .stores = LargeStores, .groups = LargeGroups });
    const SparkCmdStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        spark: SparseSet(Spark),
    };

    const ClearEventsSys = struct {
        pub fn run(
            hits: access.WriteSingleton(EventQueue(HitEvent)),
            bounces: access.WriteSingleton(EventQueue(BounceEvent)),
            goals: access.WriteSingleton(EventQueue(GoalEvent)),
        ) void {
            hits.getMut().clearRetainingCapacity();
            bounces.getMut().clearRetainingCapacity();
            goals.getMut().clearRetainingCapacity();
        }
    };
    const SnapshotPrevSys = struct {
        pub fn run(pos: access.Read(Pos), prev: access.Write(PrevPos)) void {
            for (pos.entities(), pos.values()) |eid, p| {
                if (prev.getMut(eid)) |pp| {
                    pp.* = .{ .x = p.x, .y = p.y };
                }
            }
        }
    };
    const TickCounterSys = struct {
        pub fn run(state: access.WriteSingleton(MatchState)) void {
            state.getMut().ticks += 1;
        }
    };
    const InputMoveSys = struct {
        pub fn run(
            ctx: SimCtx,
            input: access.ReadSingleton(InputBuf),
            paddles: access.Read(Paddle),
            pos: access.Write(Pos),
        ) void {
            for (paddles.entities()) |eid| {
                if (pos.getMut(eid)) |p| p.y += input.get().dy * ctx.dt;
            }
        }
    };
    const IntegrateSys = struct {
        pub fn run(
            ctx: SimCtx,
            movers: access.Group(.movers, .{ .pos = access.Write(Pos), .vel = access.Read(Vel) }),
        ) void {
            const g = movers.slice();
            for (g.pos, g.vel) |*p, v| {
                p.x += v.dx * ctx.dt;
                p.y += v.dy * ctx.dt;
            }
        }
    };
    const PaddleCollideSys = struct {
        pub fn run(
            balls: access.Read(Ball),
            pos: access.Read(Pos),
            hits: access.EventWriter(HitEvent),
        ) !void {
            for (balls.entities()) |eid| {
                if (pos.get(eid)) |p| try hits.push(.{ .x = p.x });
            }
        }
    };
    const WallCollideSys = struct {
        pub fn run(
            balls: access.Read(Ball),
            pos: access.Read(Pos),
            bounces: access.EventWriter(BounceEvent),
        ) !void {
            for (balls.entities()) |eid| {
                if (pos.get(eid)) |p| try bounces.push(.{ .y = p.y });
            }
        }
    };
    const GoalDetectSys = struct {
        pub fn run(
            balls: access.Read(Ball),
            goals: access.EventWriter(GoalEvent),
        ) !void {
            if (balls.count() > 0) try goals.push(.{ .side = 1 });
        }
    };
    const HitFxSys = struct {
        pub fn run(
            hits: access.EventReader(HitEvent),
            cmds: *Commands(SparkCmdStores),
        ) !void {
            for (hits.items()) |ev| {
                const e = try cmds.spawn();
                try cmds.add(e, .pos, .{ .x = ev.x, .y = 0 });
                try cmds.add(e, .vel, .{ .dx = 1, .dy = 1 });
                try cmds.add(e, .spark, .{ .ttl = 0.5 });
            }
        }
    };
    const ScoreSys = struct {
        pub fn run(
            hits: access.EventReader(HitEvent),
            goals: access.EventReader(GoalEvent),
            state: access.WriteSingleton(MatchState),
        ) void {
            state.getMut().hits += @intCast(hits.len());
            state.getMut().goals += @intCast(goals.len());
        }
    };
    const SparkAgeSys = struct {
        pub fn run(
            ctx: SimCtx,
            entities: access.Entities,
            sparks: access.Write(Spark),
            cmds: *Commands(world_mod.Empty),
        ) !void {
            for (sparks.entities(), sparks.valuesMut()) |eid, *sp| {
                sp.ttl -= ctx.dt;
                if (sp.ttl <= 0) {
                    if (entities.ref(eid)) |r| try cmds.destroy(r);
                }
            }
        }
    };
    const TrailFadeSys = struct {
        pub fn run(ctx: SimCtx, trails: access.Write(Trail)) void {
            for (trails.valuesMut()) |*tr| tr.alpha -= ctx.dt;
        }
    };

    // Explicitly NO caller @setEvalBranchQuota wrapper around Schedule, init, or formatPlan!
    const LargeSchedule = Schedule(LargeWorld, SimCtx, .{
        stage(.prepare, .{ ClearEventsSys, SnapshotPrevSys, TickCounterSys }),
        stage(.input, .{InputMoveSys}),
        stage(.integrate, .{IntegrateSys}),
        stage(.collide, .{ PaddleCollideSys, WallCollideSys, GoalDetectSys }),
        stage(.react, .{ HitFxSys, ScoreSys }),
        stage(.cleanup, .{ SparkAgeSys, TrailFadeSys }),
    });

    const plan = comptime LargeSchedule.formatPlan();
    try testing.expect(std.mem.indexOf(u8, plan, "Stage 'prepare'") != null);
    try testing.expect(std.mem.indexOf(u8, plan, "Stage 'cleanup'") != null);
    try testing.expectEqual(@as(usize, 6), LargeSchedule.stage_count);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    for ([_]?std.Io{ null, io }) |maybe_io| {
        var world = LargeWorld.init(testing.allocator);
        defer world.deinit();
        var sched = try LargeSchedule.init(testing.allocator);
        defer sched.deinit();

        const b = try world.createEntity();
        try world.addComponent(b, .pos, .{ .x = 1, .y = 2 });
        try world.addComponent(b, .vel, .{ .dx = 2, .dy = 0 });
        try world.addComponent(b, .ball, .{ .speed = 2 });

        if (maybe_io) |run_io| {
            try sched.runMultiThreaded(&world, .{ .dt = 0.5 }, run_io);
        } else {
            try sched.runSingleThreaded(&world, .{ .dt = 0.5 });
        }

        try testing.expectEqual(@as(u32, 1), world.stores.match_state.get().ticks);
        try testing.expectEqual(@as(u32, 1), world.stores.match_state.get().hits);
        try testing.expectEqual(@as(u32, 1), world.stores.match_state.get().goals);
        // HitFxSys spawned 1 spark with ttl 0.5; SparkAgeSys aged it by 0.5 and destroyed it in .cleanup
        try testing.expectEqual(@as(usize, 0), world.stores.spark.count());
        try testing.expectEqual(@as(usize, 1), world.groupView(.movers).size());
    }
}
