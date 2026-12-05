//! zecs — comptime Zig ECS (paged sparse-set, EnTT-style full-owning groups).
//!
//! Import as `@import("ecs")`. Package name in `build.zig.zon` is `zecs`.
const std = @import("std");

pub const World = @import("world.zig").World;
pub const WorldWithGroups = @import("world.zig").WorldWithGroups;
pub const WorldWithRender = @import("world.zig").WorldWithRender;
pub const WorldWithGroupsAndRender = @import("world.zig").WorldWithGroupsAndRender;
pub const Empty = @import("world.zig").Empty;

pub const EntityIdType = @import("entity/constants.zig").EntityIdType;
pub const GenerationType = @import("entity/constants.zig").GenerationType;
pub const EntityRef = @import("entity/constants.zig").EntityRef;
pub const isAlive = @import("entity/constants.zig").isAlive;
pub const getComponent = @import("entity/constants.zig").getComponent;

pub const StoreKind = @import("store/store_kind.zig").StoreKind;
pub const SparseSet = @import("store/sparse_set.zig").SparseSet;
pub const GroupHook = @import("store/sparse_set.zig").GroupHook;
pub const Singleton = @import("store/singleton.zig").Singleton;

pub const FullOwning = @import("group/group.zig").FullOwning;
pub const FullOwningGroup = @import("group/group.zig").FullOwningGroup;

pub const SlidingWindow = @import("shared/sliding_window.zig").SlidingWindow;

pub const query = @import("query/query.zig").query;
pub const queryExclude = @import("query/query.zig").queryExclude;
pub const makeQueries = @import("query/query.zig").makeQueries;

pub const CommandQueues = @import("command/command_queues.zig").CommandQueues;

pub const InputState = @import("input/input_state.zig").InputState;
pub const Key = @import("input/input_state.zig").Key;
pub const MouseButton = @import("input/input_state.zig").MouseButton;
pub const Vec2 = @import("input/input_state.zig").Vec2;

pub const ThrottledSystem = @import("system/throttled_system.zig").ThrottledSystem;
pub const ThrottledSystemN = @import("system/throttled_system.zig").ThrottledSystemN;
pub const Metrics = @import("system/throttled_system.zig").Metrics;

test {
    std.testing.refAllDecls(@This());
    _ = @import("store/sparse_set_sort.zig");
    _ = @import("group/group.zig");
}
