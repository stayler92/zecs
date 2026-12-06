//! Encapsulated stage execution backends consuming a comptime `ConflictGraph`.
//!
//! Both backends share the exact same comptime `Graph` + `dispatchFn(comptime idx, env)`
//! contract:
//! - `SingleThreadRunner`: zero-thread, zero-atomic, zero-`std.Io` inline execution
//!   in system declaration order (suitable for WASM, TUI, and deterministic tests).
//! - `TaskDagRunner`: 3B stack-allocated atomic-countdown Task DAG runner built on
//!   Zig 0.17 `std.Io` (`std.Io.Group`, `std.Io.Mutex`, `std.Io.Condition`), with:
//!   - zero per-tick heap allocations in the dispatcher,
//!   - inline continuation chaining on the hot worker / caller thread,
//!   - strict `.main_thread` pinning onto the calling thread,
//!   - zero-overhead fast paths for empty, single-task, and all-main-thread stages,
//!   - safe first-error capture that drains all in-flight tasks before unwinding stack state.
const std = @import("std");
const ThreadAffinity = @import("access.zig").ThreadAffinity;
const log = @import("../log.zig");

/// Zero-thread, zero-atomic single-threaded stage runner.
///
/// Lazy compilation in Zig ensures callers that only use `runSingleThreaded`
/// never reference `TaskDagRunner` or `std.Io`.
pub const SingleThreadRunner = struct {
    pub fn run(
        comptime Graph: type,
        env: anytype,
        comptime dispatchFn: anytype,
    ) anyerror!void {
        inline for (0..Graph.system_count) |i| {
            try dispatchFn(i, env);
        }
    }
};

/// Stack-allocated atomic-countdown Task DAG runner built on Zig 0.17 `std.Io`.
pub const TaskDagRunner = struct {
    pub fn run(
        comptime Graph: type,
        env: anytype,
        io: std.Io,
        comptime dispatchFn: anytype,
    ) anyerror!void {
        const N = Graph.system_count;
        if (comptime N == 0) return;

        // Fast path: single-system or all-main-thread stage runs inline with
        // zero atomics and zero std.Io.Group overhead.
        if (comptime N == 1 or Graph.all_main_thread) {
            log.debug(.executor, "TaskDagRunner.run: inline fast path ({d} tasks, all_main_thread={})", .{
                N,
                Graph.all_main_thread,
            });
            inline for (0..N) |i| {
                try dispatchFn(i, env);
            }
            return;
        }

        log.debug(.executor, "TaskDagRunner.run: DAG dispatch ({d} tasks, {d} roots, has_main_thread={})", .{
            N,
            Graph.roots.len,
            Graph.has_main_thread,
        });

        const EnvPtr = @TypeOf(env);

        const Runner = struct {
            const State = struct {
                env: EnvPtr,
                io: std.Io,
                io_group: std.Io.Group = .init,
                remaining_deps: [N]std.atomic.Value(u16),
                remaining_tasks: std.atomic.Value(u16) = .init(@intCast(N)),
                has_err: std.atomic.Value(bool) = .init(false),
                err_mutex: std.Io.Mutex = .init,
                first_err: ?anyerror = null,
                main_mutex: std.Io.Mutex = .init,
                main_cond: std.Io.Condition = .init,
                main_buf: [N]u16 = undefined,
                main_head: u16 = 0,
                main_tail: u16 = 0,
            };

            fn dispatchRuntime(task_idx: u16, e: EnvPtr) anyerror!void {
                switch (task_idx) {
                    inline 0...N - 1 => |idx| return dispatchFn(idx, e),
                    else => unreachable,
                }
            }

            fn recordError(state: *State, task_idx: u16, err: anyerror) void {
                log.warn(.executor, "TaskDagRunner: task {d} failed with error.{t}; draining in-flight tasks", .{
                    task_idx,
                    err,
                });
                state.err_mutex.lockUncancelable(state.io);
                defer state.err_mutex.unlock(state.io);
                if (state.first_err == null) {
                    state.first_err = err;
                }
                state.has_err.store(true, .release);
            }

            fn pushMainTask(state: *State, task_idx: u16) void {
                state.main_mutex.lockUncancelable(state.io);
                std.debug.assert(state.main_tail < N);
                state.main_buf[state.main_tail] = task_idx;
                state.main_tail += 1;
                state.main_mutex.unlock(state.io);
                state.main_cond.signal(state.io);
            }

            fn completeTaskAndUnlock(
                state: *State,
                task_idx: u16,
                comptime on_main_thread: bool,
            ) ?u16 {
                var next_inline: ?u16 = null;

                switch (task_idx) {
                    inline 0...N - 1 => |idx| {
                        inline for (Graph.dependents[idx]) |dep| {
                            const prev_deps = state.remaining_deps[dep].fetchSub(1, .acq_rel);
                            if (prev_deps == 1) {
                                if (comptime Graph.affinities[dep] == .main_thread) {
                                    if (comptime on_main_thread) {
                                        if (next_inline == null) {
                                            log.trace(.executor, "TaskDagRunner: task {d} unlocked main task {d} (inline chain)", .{ idx, dep });
                                            next_inline = dep;
                                        } else {
                                            log.trace(.executor, "TaskDagRunner: task {d} unlocked main task {d} (queued)", .{ idx, dep });
                                            pushMainTask(state, dep);
                                        }
                                    } else {
                                        log.trace(.executor, "TaskDagRunner: worker task {d} unlocked main task {d} (queued)", .{ idx, dep });
                                        pushMainTask(state, dep);
                                    }
                                } else {
                                    if (comptime !on_main_thread) {
                                        if (next_inline == null) {
                                            log.trace(.executor, "TaskDagRunner: task {d} unlocked task {d} (inline chain)", .{ idx, dep });
                                            next_inline = dep;
                                        } else {
                                            log.trace(.executor, "TaskDagRunner: task {d} unlocked task {d} (async spawn)", .{ idx, dep });
                                            state.io_group.async(state.io, workerEntry, .{ state, dep });
                                        }
                                    } else {
                                        log.trace(.executor, "TaskDagRunner: main task {d} unlocked task {d} (async spawn)", .{ idx, dep });
                                        state.io_group.async(state.io, workerEntry, .{ state, dep });
                                    }
                                }
                            } else {
                                log.trace(.executor, "TaskDagRunner: task {d} decremented dep {d} ({d}->{d})", .{
                                    idx,
                                    dep,
                                    prev_deps,
                                    prev_deps - 1,
                                });
                            }
                        }
                    },
                    else => unreachable,
                }

                // Decrement remaining_tasks AFTER all dependents have been dispatched or
                // enqueued so `remaining_tasks == 0` guarantees no further `io_group.async`
                // calls can occur before the caller calls `io_group.await(io)`.
                if (state.remaining_tasks.fetchSub(1, .acq_rel) == 1) {
                    state.main_mutex.lockUncancelable(state.io);
                    state.main_mutex.unlock(state.io);
                    state.main_cond.signal(state.io);
                }

                return next_inline;
            }

            fn workerEntry(state: *State, start_idx: u16) void {
                var cur: ?u16 = start_idx;
                while (cur) |task_idx| {
                    if (!state.has_err.load(.acquire)) {
                        dispatchRuntime(task_idx, state.env) catch |err| {
                            recordError(state, task_idx, err);
                        };
                    } else {
                        log.trace(.executor, "TaskDagRunner: skipped worker task {d} due to prior error", .{task_idx});
                    }
                    cur = completeTaskAndUnlock(state, task_idx, false);
                }
            }

            fn runMainChain(state: *State, start_idx: u16) void {
                var cur: ?u16 = start_idx;
                while (cur) |task_idx| {
                    if (!state.has_err.load(.acquire)) {
                        dispatchRuntime(task_idx, state.env) catch |err| {
                            recordError(state, task_idx, err);
                        };
                    } else {
                        log.trace(.executor, "TaskDagRunner: skipped main task {d} due to prior error", .{task_idx});
                    }
                    cur = completeTaskAndUnlock(state, task_idx, true);
                }
            }
        };

        var init_deps: [N]std.atomic.Value(u16) = undefined;
        inline for (0..N) |i| {
            init_deps[i] = .init(Graph.in_degrees[i]);
        }

        var state: Runner.State = .{
            .env = env,
            .io = io,
            .remaining_deps = init_deps,
        };

        if (comptime Graph.has_main_thread) {
            // Seed main-thread roots into main_buf before spawning any workers.
            inline for (Graph.roots) |root| {
                if (comptime Graph.affinities[root] == .main_thread) {
                    state.main_buf[state.main_tail] = root;
                    state.main_tail += 1;
                }
            }
            // Spawn all any-thread roots.
            inline for (Graph.roots) |root| {
                if (comptime Graph.affinities[root] == .any_thread) {
                    state.io_group.async(io, Runner.workerEntry, .{ &state, root });
                }
            }

            // Calling thread drains ready `.main_thread` tasks until all N tasks complete.
            while (true) {
                const maybe_task: ?u16 = blk: {
                    state.main_mutex.lockUncancelable(io);
                    defer state.main_mutex.unlock(io);
                    while (true) {
                        if (state.main_head < state.main_tail) {
                            const idx = state.main_buf[state.main_head];
                            state.main_head += 1;
                            break :blk idx;
                        }
                        if (state.remaining_tasks.load(.acquire) == 0) {
                            break :blk null;
                        }
                        state.main_cond.waitUncancelable(io, &state.main_mutex);
                    }
                };
                const task_idx = maybe_task orelse break;
                Runner.runMainChain(&state, task_idx);
            }
        } else {
            // No main-thread tasks: spawn roots[1..] and run roots[0] inline on the
            // calling thread for zero-round-trip latency.
            inline for (Graph.roots[1..]) |root| {
                state.io_group.async(io, Runner.workerEntry, .{ &state, root });
            }
            if (comptime Graph.roots.len > 0) {
                Runner.workerEntry(&state, Graph.roots[0]);
            }

            // Wait for any remaining worker chains to complete.
            state.main_mutex.lockUncancelable(io);
            while (state.remaining_tasks.load(.acquire) != 0) {
                state.main_cond.waitUncancelable(io, &state.main_mutex);
            }
            state.main_mutex.unlock(io);
        }

        // Guarantee every spawned worker has completely exited before stack `state` unwinds.
        const await_res = state.io_group.await(io);
        if (state.first_err) |err| return err;
        try await_res;
    }
};

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;

/// Helper synthetic graph builder for testing executor topologies directly.
fn MockGraph(
    comptime N: usize,
    comptime in_deg: [N]u16,
    comptime root_list: []const u16,
    comptime dep_lists: [N][]const u16,
    comptime aff_list: [N]ThreadAffinity,
) type {
    return struct {
        pub const system_count: usize = N;
        pub const in_degrees: [N]u16 = in_deg;
        pub const roots: []const u16 = root_list;
        pub const dependents: [N][]const u16 = dep_lists;
        pub const affinities: [N]ThreadAffinity = aff_list;
        pub const has_main_thread: bool = blk: {
            for (aff_list) |a| {
                if (a == .main_thread) break :blk true;
            }
            break :blk false;
        };
        pub const all_main_thread: bool = blk: {
            if (N == 0) break :blk false;
            for (aff_list) |a| {
                if (a != .main_thread) break :blk false;
            }
            break :blk true;
        };
    };
}

test "SingleThreadRunner - executes in declaration order and propagates error immediately" {
    const G = MockGraph(
        3,
        .{ 0, 1, 1 },
        &.{0},
        .{ &.{1}, &.{2}, &.{} },
        .{ .any_thread, .any_thread, .any_thread },
    );

    const Env = struct {
        order: [3]usize = @splat(99),
        len: usize = 0,
        fail_at: ?usize = null,

        fn dispatch(comptime idx: usize, self: *@This()) anyerror!void {
            if (self.fail_at) |f| {
                if (idx == f) return error.Boom;
            }
            self.order[self.len] = idx;
            self.len += 1;
        }
    };

    var env: Env = .{};
    try SingleThreadRunner.run(G, &env, Env.dispatch);
    try testing.expectEqual(@as(usize, 3), env.len);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, &env.order);

    var env_err: Env = .{ .fail_at = 1 };
    try testing.expectError(error.Boom, SingleThreadRunner.run(G, &env_err, Env.dispatch));
    try testing.expectEqual(@as(usize, 1), env_err.len);
    try testing.expectEqual(@as(usize, 0), env_err.order[0]);
}

test "TaskDagRunner - empty, single-task, and all-main-thread fast paths" {
    const EmptyG = MockGraph(0, .{}, &.{}, .{}, .{});
    const SingleG = MockGraph(1, .{0}, &.{0}, .{&.{}}, .{.any_thread});
    const AllMainG = MockGraph(
        2,
        .{ 0, 1 },
        &.{0},
        .{ &.{1}, &.{} },
        .{ .main_thread, .main_thread },
    );

    const Env = struct {
        count: usize = 0,
        main_tid: std.Thread.Id,
        fn dispatch(comptime _: usize, self: *@This()) anyerror!void {
            if (std.Thread.getCurrentId() != self.main_tid) return error.WrongThread;
            self.count += 1;
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env: Env = .{ .main_tid = std.Thread.getCurrentId() };
    try TaskDagRunner.run(EmptyG, &env, io, Env.dispatch);
    try testing.expectEqual(@as(usize, 0), env.count);

    try TaskDagRunner.run(SingleG, &env, io, Env.dispatch);
    try testing.expectEqual(@as(usize, 1), env.count);

    try TaskDagRunner.run(AllMainG, &env, io, Env.dispatch);
    try testing.expectEqual(@as(usize, 3), env.count);
}

test "TaskDagRunner - independent chains A1->A2 and B1->B2 execute concurrently and respect edges" {
    // 0 (A1) -> 1 (A2), 2 (B1) -> 3 (B2)
    const G = MockGraph(
        4,
        .{ 0, 1, 0, 1 },
        &.{ 0, 2 },
        .{ &.{1}, &.{}, &.{3}, &.{} },
        .{ .any_thread, .any_thread, .any_thread, .any_thread },
    );

    const Env = struct {
        a1_done: std.atomic.Value(bool) = .init(false),
        b1_done: std.atomic.Value(bool) = .init(false),
        a2_val: i32 = 0,
        b2_val: i32 = 0,
        a1_val: i32 = 0,
        b1_val: i32 = 0,

        fn dispatch(comptime idx: usize, self: *@This()) anyerror!void {
            switch (idx) {
                0 => {
                    self.a1_val = 10;
                    self.a1_done.store(true, .release);
                },
                1 => {
                    if (!self.a1_done.load(.acquire)) return error.OrderViolation;
                    self.a2_val = self.a1_val * 2;
                },
                2 => {
                    self.b1_val = 7;
                    self.b1_done.store(true, .release);
                },
                3 => {
                    if (!self.b1_done.load(.acquire)) return error.OrderViolation;
                    self.b2_val = self.b1_val * 3;
                },
                else => unreachable,
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    for (0..32) |_| {
        var env: Env = .{};
        try TaskDagRunner.run(G, &env, io, Env.dispatch);
        try testing.expectEqual(@as(i32, 20), env.a2_val);
        try testing.expectEqual(@as(i32, 21), env.b2_val);
    }
}

test "TaskDagRunner - diamond DAG with fan-out and fan-in enforces all happens-before edges" {
    // 0 -> 1, 0 -> 2, 1 -> 3, 2 -> 3
    const G = MockGraph(
        4,
        .{ 0, 1, 1, 2 },
        &.{0},
        .{ &.{ 1, 2 }, &.{3}, &.{3}, &.{} },
        .{ .any_thread, .any_thread, .any_thread, .any_thread },
    );

    const Env = struct {
        v0: i32 = 0,
        v1: i32 = 0,
        v2: i32 = 0,
        v3: i32 = 0,

        fn dispatch(comptime idx: usize, self: *@This()) anyerror!void {
            switch (idx) {
                0 => self.v0 = 5,
                1 => self.v1 = self.v0 + 10,
                2 => self.v2 = self.v0 + 20,
                3 => self.v3 = self.v1 + self.v2,
                else => unreachable,
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    for (0..32) |_| {
        var env: Env = .{};
        try TaskDagRunner.run(G, &env, io, Env.dispatch);
        try testing.expectEqual(@as(i32, 40), env.v3);
    }
}

test "TaskDagRunner - main_thread tasks always execute on calling thread (multi-threaded and eager fallback)" {
    // 0 (any) -> 2 (main) -> 3 (any), 1 (main) -> 3 (any)
    const G = MockGraph(
        4,
        .{ 0, 0, 1, 2 },
        &.{ 0, 1 },
        .{ &.{2}, &.{3}, &.{3}, &.{} },
        .{ .any_thread, .main_thread, .main_thread, .any_thread },
    );

    const Env = struct {
        caller_tid: std.Thread.Id,
        ran: [4]std.atomic.Value(u32) = .{ .init(0), .init(0), .init(0), .init(0) },
        tids: [4]std.Thread.Id = undefined,

        fn dispatch(comptime idx: usize, self: *@This()) anyerror!void {
            const tid = std.Thread.getCurrentId();
            self.tids[idx] = tid;
            if (comptime (idx == 1 or idx == 2)) {
                if (tid != self.caller_tid) return error.NotOnMainThread;
            }
            _ = self.ran[idx].fetchAdd(1, .acq_rel);
        }
    };

    // Multi-threaded pool
    {
        var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
        defer threaded.deinit();
        const io = threaded.io();

        for (0..24) |_| {
            var env: Env = .{ .caller_tid = std.Thread.getCurrentId() };
            try TaskDagRunner.run(G, &env, io, Env.dispatch);
            for (0..4) |i| try testing.expectEqual(@as(u32, 1), env.ran[i].load(.acquire));
            try testing.expectEqual(env.caller_tid, env.tids[1]);
            try testing.expectEqual(env.caller_tid, env.tids[2]);
        }
    }

    // Eager single-threaded Io fallback (.async_limit = .nothing)
    {
        var eager_io: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
        defer eager_io.deinit();
        const io = eager_io.io();

        var env: Env = .{ .caller_tid = std.Thread.getCurrentId() };
        try TaskDagRunner.run(G, &env, io, Env.dispatch);
        for (0..4) |i| try testing.expectEqual(@as(u32, 1), env.ran[i].load(.acquire));
        try testing.expectEqual(env.caller_tid, env.tids[1]);
        try testing.expectEqual(env.caller_tid, env.tids[2]);
    }
}

test "TaskDagRunner - worker error drains in-flight tasks safely and skips dependents" {
    // 0 (fails) -> 1 (must be skipped), 2 (sibling in-flight) -> 3 (may be skipped or run)
    const G = MockGraph(
        4,
        .{ 0, 1, 0, 1 },
        &.{ 0, 2 },
        .{ &.{1}, &.{}, &.{3}, &.{} },
        .{ .any_thread, .any_thread, .any_thread, .any_thread },
    );

    const Env = struct {
        in_flight: std.atomic.Value(i32) = .init(0),
        skipped_dep_ran: std.atomic.Value(bool) = .init(false),

        fn dispatch(comptime idx: usize, self: *@This()) anyerror!void {
            _ = self.in_flight.fetchAdd(1, .acq_rel);
            defer _ = self.in_flight.fetchSub(1, .acq_rel);

            switch (idx) {
                0 => return error.SimulatedFailure,
                1 => self.skipped_dep_ran.store(true, .release),
                2 => {
                    // Brief work to overlap with task 0's error return
                    var acc: u64 = 0;
                    for (0..10_000) |k| acc +%= k;
                    std.mem.doNotOptimizeAway(acc);
                },
                3 => {},
                else => unreachable,
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(4) });
    defer threaded.deinit();
    const io = threaded.io();

    for (0..16) |_| {
        var env: Env = .{};
        try testing.expectError(error.SimulatedFailure, TaskDagRunner.run(G, &env, io, Env.dispatch));
        // Every in-flight task must have completely exited before TaskDagRunner.run returned!
        try testing.expectEqual(@as(i32, 0), env.in_flight.load(.acquire));
        try testing.expect(!env.skipped_dep_ran.load(.acquire));
    }
}
