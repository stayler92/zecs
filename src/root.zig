//! zecs — comptime Zig ECS (paged sparse-set, EnTT-style full-owning groups).
//!
//! Import as `@import("ecs")`. Package name in `build.zig.zon` is `zecs`.
const std = @import("std");

pub const World = @import("world.zig").World;
pub const WorldConfig = @import("world.zig").WorldConfig;
pub const Empty = @import("world.zig").Empty;
pub const EntityRegistryView = @import("world.zig").EntityRegistryView;
pub const LoadEntityRegistryError = @import("world.zig").LoadEntityRegistryError;
pub const SnapshotRestoreError = @import("snapshot.zig").SnapshotRestoreError;

pub const EntityIdType = @import("entity/constants.zig").EntityIdType;
pub const GenerationType = @import("entity/constants.zig").GenerationType;
pub const EntityRef = @import("entity/constants.zig").EntityRef;
pub const EntityReserver = @import("entity/reserver.zig").EntityReserver;

pub const StoreKind = @import("store/store_kind.zig").StoreKind;
pub const SparseSet = @import("store/sparse_set.zig").SparseSet;
pub const Singleton = @import("store/singleton.zig").Singleton;

pub const FullOwning = @import("group/group.zig").FullOwning;
pub const FullOwningGroup = @import("group/group.zig").FullOwningGroup;

pub const Commands = @import("command/commands.zig").Commands;

pub const EventQueue = @import("event/event_queue.zig").EventQueue;
pub const FixedClock = @import("time/fixed_clock.zig").FixedClock;

pub const MergeStructs = @import("shared/merge_structs.zig").MergeStructs;
pub const SlidingWindow = @import("shared/sliding_window.zig").SlidingWindow;

const access_mod = @import("schedule/access.zig");
pub const Read = access_mod.Read;
pub const Write = access_mod.Write;
pub const ReadField = access_mod.ReadField;
pub const WriteField = access_mod.WriteField;
pub const ReadSingleton = access_mod.ReadSingleton;
pub const WriteSingleton = access_mod.WriteSingleton;
pub const ReadSingletonField = access_mod.ReadSingletonField;
pub const WriteSingletonField = access_mod.WriteSingletonField;
pub const Entities = access_mod.Entities;
pub const Group = access_mod.Group;
pub const EventReader = access_mod.EventReader;
pub const EventWriter = access_mod.EventWriter;
pub const ThreadAffinity = access_mod.ThreadAffinity;

pub const ConflictGraph = @import("schedule/conflict_graph.zig").ConflictGraph;
pub const Schedule = @import("schedule/schedule.zig").Schedule;
pub const stage = @import("schedule/schedule.zig").stage;

const join_mod = @import("schedule/join.zig");
pub const join = join_mod.join;
pub const joinExclude = join_mod.joinExclude;
pub const JoinIterator = join_mod.JoinIterator;

pub const log = @import("log.zig");
pub const LogLevel = log.Level;
pub const LogCategory = log.Category;
pub const LogCategorySet = log.CategorySet;

test "root - exports generic mechanics without legacy wrappers or device schemas" {
    const Root = @This();
    try std.testing.expect(@hasDecl(Root, "World"));
    try std.testing.expect(@hasDecl(Root, "WorldConfig"));
    try std.testing.expect(@hasDecl(Root, "Empty"));
    try std.testing.expect(@hasDecl(Root, "EntityRegistryView"));
    try std.testing.expect(@hasDecl(Root, "LoadEntityRegistryError"));
    try std.testing.expect(@hasDecl(Root, "SnapshotRestoreError"));
    try std.testing.expect(@hasDecl(Root, "MergeStructs"));
    try std.testing.expect(@hasDecl(Root, "EntityIdType"));
    try std.testing.expect(@hasDecl(Root, "GenerationType"));
    try std.testing.expect(@hasDecl(Root, "EntityRef"));
    try std.testing.expect(@hasDecl(Root, "EntityReserver"));
    try std.testing.expect(@hasDecl(Root, "StoreKind"));
    try std.testing.expect(@hasDecl(Root, "SparseSet"));
    try std.testing.expect(@hasDecl(Root, "Singleton"));
    try std.testing.expect(@hasDecl(Root, "FullOwning"));
    try std.testing.expect(@hasDecl(Root, "FullOwningGroup"));
    try std.testing.expect(@hasDecl(Root, "Commands"));
    try std.testing.expect(@hasDecl(Root, "EventQueue"));
    try std.testing.expect(@hasDecl(Root, "FixedClock"));
    try std.testing.expect(@hasDecl(Root, "SlidingWindow"));

    // Schedule & system-access exports
    try std.testing.expect(@hasDecl(Root, "Schedule"));
    try std.testing.expect(@hasDecl(Root, "stage"));
    try std.testing.expect(@hasDecl(Root, "Read"));
    try std.testing.expect(@hasDecl(Root, "Write"));
    try std.testing.expect(@hasDecl(Root, "ReadField"));
    try std.testing.expect(@hasDecl(Root, "WriteField"));
    try std.testing.expect(@hasDecl(Root, "ReadSingleton"));
    try std.testing.expect(@hasDecl(Root, "WriteSingleton"));
    try std.testing.expect(@hasDecl(Root, "ReadSingletonField"));
    try std.testing.expect(@hasDecl(Root, "WriteSingletonField"));
    try std.testing.expect(@hasDecl(Root, "Entities"));
    try std.testing.expect(@hasDecl(Root, "Group"));
    try std.testing.expect(@hasDecl(Root, "EventReader"));
    try std.testing.expect(@hasDecl(Root, "EventWriter"));
    try std.testing.expect(@hasDecl(Root, "ThreadAffinity"));
    try std.testing.expect(@hasDecl(Root, "ConflictGraph"));
    try std.testing.expect(@hasDecl(Root, "join"));
    try std.testing.expect(@hasDecl(Root, "joinExclude"));
    try std.testing.expect(@hasDecl(Root, "JoinIterator"));
    try std.testing.expect(@hasDecl(Root, "log"));
    try std.testing.expect(@hasDecl(Root, "LogLevel"));
    try std.testing.expect(@hasDecl(Root, "LogCategory"));
    try std.testing.expect(@hasDecl(Root, "LogCategorySet"));

    try std.testing.expect(!@hasDecl(Root, "isAlive"));
    try std.testing.expect(!@hasDecl(Root, "getComponent"));
    try std.testing.expect(!@hasDecl(Root, "GroupState"));
    try std.testing.expect(!@hasDecl(Root, "query"));
    try std.testing.expect(!@hasDecl(Root, "queryExclude"));
    try std.testing.expect(!@hasDecl(Root, "makeQueries"));
    try std.testing.expect(!@hasDecl(Root, "Query"));
    try std.testing.expect(!@hasDecl(Root, "QueryExclude"));
    try std.testing.expect(!@hasDecl(Root, "WorldWithGroups"));
    try std.testing.expect(!@hasDecl(Root, "WorldWithRender"));
    try std.testing.expect(!@hasDecl(Root, "WorldWithGroupsAndRender"));
    try std.testing.expect(!@hasDecl(Root, "GroupHook"));
    try std.testing.expect(!@hasDecl(Root, "CommandQueues"));
    try std.testing.expect(!@hasDecl(Root, "InputState"));
    try std.testing.expect(!@hasDecl(Root, "ThrottledSystem"));
    try std.testing.expect(!@hasDecl(Root, "ThrottledSystemN"));
    try std.testing.expect(!@hasDecl(Root, "Metrics"));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("world.zig");
    _ = @import("snapshot.zig");
    _ = @import("entity/constants.zig");
    _ = @import("entity/reserver.zig");
    _ = @import("store/sparse_set.zig");
    _ = @import("store/sparse_set_sort.zig");
    _ = @import("store/singleton.zig");
    _ = @import("group/group.zig");
    _ = @import("command/commands.zig");
    _ = @import("event/event_queue.zig");
    _ = @import("time/fixed_clock.zig");
    _ = @import("shared/bundle.zig");
    _ = @import("shared/merge_structs.zig");
    _ = @import("shared/sliding_window.zig");
    _ = @import("schedule/access.zig");
    _ = @import("schedule/join.zig");
    _ = @import("schedule/conflict_graph.zig");
    _ = @import("schedule/executor.zig");
    _ = @import("schedule/schedule.zig");
    _ = @import("log.zig");
}
