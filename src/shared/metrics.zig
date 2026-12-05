const std = @import("std");
const builtin = @import("builtin");

/// Per-system timing metrics. Present only in Debug builds; void in release.
pub const Metrics = struct {
    /// Number of times inner.update was called (actual simulation steps).
    fire_count: u64 = 0,
    /// Number of times the outer update was called (frame ticks received).
    tick_count: u64 = 0,
    /// Total accumulated debt discarded by the clamp (thundering-herd indicator).
    debt_dropped: f32 = 0.0,
    /// EMA of inner.update() wall-clock time per call (nanoseconds).
    update_ns: f64 = 0.0,

    pub fn reset(self: *@This()) void {
        self.* = .{};
    }
};
