const std = @import("std");

pub fn nanoTimestamp() i128 {
    const S = struct {
        var threaded: std.Io.Threaded = .init_single_threaded;
    };
    return @intCast(std.Io.Timestamp.now(S.threaded.io(), .awake).nanoseconds);
}
