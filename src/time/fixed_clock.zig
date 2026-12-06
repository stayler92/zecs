const std = @import("std");
const log = @import("../log.zig");

/// Pure-logic fixed-timestep accumulator with debt clamping and render interpolation `alpha`.
///
/// Typical outer loop (platform-agnostic):
/// ```zig
/// clock.accumulate(frame_dt);
/// while (clock.step()) {
///     // advance simulation by clock.step_dt
/// }
/// const a = clock.alpha();
/// // render interpolated state at `a`
/// ```
pub const FixedClock = struct {
    step_dt: f32,
    max_steps: u32 = 5,
    /// Accumulated time in f64 so repeated `step_dt` (f32) subtractions
    /// remain exact across clamped multi-step drains without f32 ULP drift.
    accumulator: f64 = 0.0,
    last_dropped: f32 = 0.0,

    pub fn init(step_dt: f32, max_steps: u32) FixedClock {
        std.debug.assert(step_dt > 0.0);
        std.debug.assert(max_steps > 0);
        return .{
            .step_dt = step_dt,
            .max_steps = max_steps,
        };
    }

    /// Add real elapsed frame time `dt` to the accumulator, clamping to
    /// `max_steps * step_dt` to prevent spiral-of-death stalls.
    /// Non-positive or NaN deltas are ignored safely.
    pub fn accumulate(self: *FixedClock, dt: f32) void {
        self.last_dropped = 0.0;
        if (!(dt > 0.0)) {
            log.trace(.clock, "FixedClock.accumulate: ignored non-positive/NaN dt={d}", .{dt});
            return; // rejects <= 0 and NaN
        }

        const step_f64: f64 = self.step_dt;
        const max_debt: f64 = step_f64 * @as(f64, @floatFromInt(self.max_steps));
        const next: f64 = self.accumulator + @as(f64, dt);
        if (next > max_debt) {
            self.last_dropped = @floatCast(next - max_debt);
            self.accumulator = max_debt;
            log.warn(.clock, "FixedClock.accumulate: clamped dt={d:.4}s, dropped={d:.4}s (max_steps={d}, step_dt={d:.4}s)", .{
                dt,
                self.last_dropped,
                self.max_steps,
                self.step_dt,
            });
        } else {
            self.accumulator = next;
            log.trace(.clock, "FixedClock.accumulate: dt={d:.4}s, accumulator={d:.4}s", .{
                dt,
                self.accumulator,
            });
        }
    }

    /// Consume one fixed `step_dt` from the accumulator if available.
    pub fn step(self: *FixedClock) bool {
        const step_f64: f64 = self.step_dt;
        if (self.accumulator >= step_f64) {
            self.accumulator -= step_f64;
            if (self.accumulator < 0.0) self.accumulator = 0.0;
            log.trace(.clock, "FixedClock.step: consumed {d:.4}s (remaining={d:.4}s)", .{
                self.step_dt,
                self.accumulator,
            });
            return true;
        }
        return false;
    }

    /// Normalized remainder in `[0.0, 1.0)` representing progress toward the next
    /// fixed step for render interpolation.
    pub fn alpha(self: FixedClock) f32 {
        const step_f64: f64 = self.step_dt;
        const raw: f32 = @floatCast(self.accumulator / step_f64);
        return std.math.clamp(raw, 0.0, 1.0);
    }

    /// Reset accumulated time and last-dropped metric to zero.
    pub fn reset(self: *FixedClock) void {
        log.trace(.clock, "FixedClock.reset: cleared accumulator={d:.4}s", .{self.accumulator});
        self.accumulator = 0.0;
        self.last_dropped = 0.0;
    }
};

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const EventQueue = @import("../event/event_queue.zig").EventQueue;

test "FixedClock - small delta yields 0 steps and fractional alpha" {
    var clock = FixedClock.init(0.016, 5);
    clock.accumulate(0.008);

    try testing.expect(!clock.step());
    try testing.expectApproxEqAbs(@as(f32, 0.5), clock.alpha(), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.0), clock.last_dropped, 1e-6);
}

test "FixedClock - large delta drains exact steps and carries remainder" {
    var clock = FixedClock.init(0.016, 5);
    clock.accumulate(0.040);

    var steps: u32 = 0;
    while (clock.step()) steps += 1;

    try testing.expectEqual(@as(u32, 2), steps);
    try testing.expectApproxEqAbs(@as(f64, 0.008), clock.accumulator, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), clock.alpha(), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), clock.last_dropped, 1e-6);
}

test "FixedClock - excessive delta clamps debt to max_steps and reports dropped time" {
    inline for (.{ @as(f32, 0.016), @as(f32, 1.0 / 60.0), @as(f32, 0.1) }) |step_dt| {
        var clock = FixedClock.init(step_dt, 5);
        clock.accumulate(2.0);

        try testing.expectApproxEqAbs(2.0 - 5.0 * step_dt, clock.last_dropped, 1e-5);

        var steps: u32 = 0;
        while (clock.step()) steps += 1;

        try testing.expectEqual(@as(u32, 5), steps);
        try testing.expectEqual(@as(f32, 0.0), clock.alpha());
    }
}

test "FixedClock - negative, zero, and NaN dt are ignored safely" {
    var clock = FixedClock.init(0.016, 5);
    clock.accumulate(-1.0);
    try testing.expectEqual(@as(f64, 0.0), clock.accumulator);
    try testing.expect(!clock.step());

    clock.accumulate(0.0);
    try testing.expectEqual(@as(f64, 0.0), clock.accumulator);
    try testing.expect(!clock.step());

    clock.accumulate(std.math.nan(f32));
    try testing.expectEqual(@as(f64, 0.0), clock.accumulator);
    try testing.expect(!clock.step());
}

test "FixedClock + EventQueue - edge events persist across 0-step frames and are not double-consumed" {
    var clock = FixedClock.init(0.016, 5);
    var input: EventQueue(u8) = .empty;
    defer input.deinit(testing.allocator);

    // Frame 1: input arrives, but dt is too small for a fixed step (0 steps)
    try input.push(testing.allocator, 'J');
    clock.accumulate(0.008);
    var jumps_handled: u32 = 0;
    while (clock.step()) {
        jumps_handled += @intCast(input.len());
        input.clearRetainingCapacity();
    }
    try testing.expectEqual(@as(u32, 0), jumps_handled);
    try testing.expectEqual(@as(usize, 1), input.len());

    // Frame 2: long frame triggers 2 fixed steps; step 1 consumes & clears, step 2 sees empty
    clock.accumulate(0.032);
    var step_count: u32 = 0;
    while (clock.step()) {
        step_count += 1;
        jumps_handled += @intCast(input.len());
        input.clearRetainingCapacity();
    }
    try testing.expectEqual(@as(u32, 2), step_count);
    try testing.expectEqual(@as(u32, 1), jumps_handled);
    try testing.expect(input.isEmpty());
}
