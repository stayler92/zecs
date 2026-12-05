//! zecs — comptime Zig ECS (paged sparse-set, EnTT-style full-owning groups).
//!
//! Import as `@import("ecs")`. Package name in `build.zig.zon` is `zecs`.
const std = @import("std");

pub const World = @import("world.zig").World;
pub const WorldConfig = @import("world.zig").WorldConfig;
pub const Empty = @import("world.zig").Empty;

pub const EntityIdType = @import("entity/constants.zig").EntityIdType;
pub const GenerationType = @import("entity/constants.zig").GenerationType;
pub const EntityRef = @import("entity/constants.zig").EntityRef;
pub const EntityReserver = @import("entity/reserver.zig").EntityReserver;
pub const isAlive = @import("entity/constants.zig").isAlive;
pub const getComponent = @import("entity/constants.zig").getComponent;

pub const StoreKind = @import("store/store_kind.zig").StoreKind;
pub const SparseSet = @import("store/sparse_set.zig").SparseSet;
pub const Singleton = @import("store/singleton.zig").Singleton;

pub const FullOwning = @import("group/group.zig").FullOwning;
pub const FullOwningGroup = @import("group/group.zig").FullOwningGroup;
pub const GroupState = @import("group/group.zig").GroupState;

pub const Commands = @import("command/commands.zig").Commands;

pub const EventQueue = @import("event/event_queue.zig").EventQueue;
pub const FixedClock = @import("time/fixed_clock.zig").FixedClock;

pub const MergeStructs = @import("shared/merge_structs.zig").MergeStructs;
pub const SlidingWindow = @import("shared/sliding_window.zig").SlidingWindow;

pub const query = @import("query/query.zig").query;
pub const queryExclude = @import("query/query.zig").queryExclude;
pub const makeQueries = @import("query/query.zig").makeQueries;

pub const ThrottledSystem = @import("system/throttled_system.zig").ThrottledSystem;
pub const ThrottledSystemN = @import("system/throttled_system.zig").ThrottledSystemN;
pub const Metrics = @import("system/throttled_system.zig").Metrics;

test "root - exports generic mechanics without legacy wrappers or device schemas" {
    const Root = @This();
    try std.testing.expect(@hasDecl(Root, "World"));
    try std.testing.expect(@hasDecl(Root, "WorldConfig"));
    try std.testing.expect(@hasDecl(Root, "Empty"));
    try std.testing.expect(@hasDecl(Root, "MergeStructs"));
    try std.testing.expect(@hasDecl(Root, "SparseSet"));
    try std.testing.expect(@hasDecl(Root, "Singleton"));
    try std.testing.expect(@hasDecl(Root, "FullOwning"));
    try std.testing.expect(@hasDecl(Root, "Commands"));
    try std.testing.expect(@hasDecl(Root, "EntityReserver"));
    try std.testing.expect(@hasDecl(Root, "EventQueue"));
    try std.testing.expect(@hasDecl(Root, "FixedClock"));

    try std.testing.expect(!@hasDecl(Root, "WorldWithGroups"));
    try std.testing.expect(!@hasDecl(Root, "WorldWithRender"));
    try std.testing.expect(!@hasDecl(Root, "WorldWithGroupsAndRender"));
    try std.testing.expect(!@hasDecl(Root, "GroupHook"));
    try std.testing.expect(!@hasDecl(Root, "CommandQueues"));
    try std.testing.expect(!@hasDecl(Root, "InputState"));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("world.zig");
    _ = @import("entity/constants.zig");
    _ = @import("entity/reserver.zig");
    _ = @import("store/sparse_set.zig");
    _ = @import("store/sparse_set_sort.zig");
    _ = @import("store/singleton.zig");
    _ = @import("group/group.zig");
    _ = @import("command/commands.zig");
    _ = @import("event/event_queue.zig");
    _ = @import("time/fixed_clock.zig");
    _ = @import("shared/merge_structs.zig");
    _ = @import("shared/sliding_window.zig");
    _ = @import("query/query.zig");
    _ = @import("system/throttled_system.zig");
}
