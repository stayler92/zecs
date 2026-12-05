const std = @import("std");
const builtin = @import("builtin");
const StoreKind = @import("../store/store_kind.zig").StoreKind;
const constants = @import("../entity/constants.zig");
const EntityIdType = constants.EntityIdType;

const track_mutations = builtin.mode.runtimeSafety();

/// Free entry point — runs a query against any Stores struct.
pub fn query(stores: anytype, comptime Components: []const type) makeQueries(@TypeOf(stores.*)).Query(Components) {
    const Stores = @TypeOf(stores.*);
    const store_names = @typeInfo(Stores).@"struct".field_names;
    const QMod = makeQueries(Stores);
    const Q = QMod.Query(Components);
    var q: Q = undefined;

    var min_count: usize = std.math.maxInt(usize);
    var driver_idx: usize = 0;

    inline for (Components, 0..) |C, i| {
        const fi = comptime QMod.storeFieldIndexFor(C);
        const sptr = &@field(stores, store_names[fi]);
        @field(q.store_ptrs, std.fmt.comptimePrint("{d}", .{i})) = sptr;
        if (comptime track_mutations) {
            q.captured_versions[i] = sptr.structuralVersion();
        }
        const cnt = sptr.count();
        if (cnt < min_count) {
            min_count = cnt;
            driver_idx = i;
        }
    }

    q.driver_slot = driver_idx;
    q.driver_index = 0;
    inline for (Components, 0..) |C, i| {
        if (i == driver_idx) {
            const fi = comptime QMod.storeFieldIndexFor(C);
            const sptr = &@field(stores, store_names[fi]);
            q.driver_ids = sptr.entities();
        }
    }
    return q;
}

/// Free entry point — query with exclusion filter.
pub fn queryExclude(
    stores: anytype,
    comptime Include: []const type,
    comptime Exclude: []const type,
) makeQueries(@TypeOf(stores.*)).QueryExclude(Include, Exclude) {
    const Stores = @TypeOf(stores.*);
    const store_names = @typeInfo(Stores).@"struct".field_names;
    const QMod = makeQueries(Stores);
    const Q = QMod.QueryExclude(Include, Exclude);
    var q: Q = undefined;

    var min_count: usize = std.math.maxInt(usize);
    var driver_idx: usize = 0;

    inline for (Include, 0..) |C, i| {
        const fi = comptime QMod.storeFieldIndexFor(C);
        const sptr = &@field(stores, store_names[fi]);
        @field(q.store_ptrs, std.fmt.comptimePrint("{d}", .{i})) = sptr;
        if (comptime track_mutations) {
            q.include_versions[i] = sptr.structuralVersion();
        }
        const cnt = sptr.count();
        if (cnt < min_count) {
            min_count = cnt;
            driver_idx = i;
        }
    }
    inline for (Exclude, 0..) |E, i| {
        const fi = comptime QMod.storeFieldIndexFor(E);
        const sptr = &@field(stores, store_names[fi]);
        @field(q.exclude_ptrs, std.fmt.comptimePrint("{d}", .{i})) = sptr;
        if (comptime track_mutations) {
            q.exclude_versions[i] = sptr.structuralVersion();
        }
    }

    q.driver_slot = driver_idx;
    q.driver_index = 0;
    inline for (Include, 0..) |C, i| {
        if (i == driver_idx) {
            const fi = comptime QMod.storeFieldIndexFor(C);
            const sptr = &@field(stores, store_names[fi]);
            q.driver_ids = sptr.entities();
        }
    }
    return q;
}

/// Returns a namespace containing Query, QueryExclude, and storeFieldIndexFor,
/// all parameterised on the store fields of a specific World instantiation.
pub fn makeQueries(comptime Stores: type) type {
    const store_types = @typeInfo(Stores).@"struct".field_types;
    return struct {
        pub inline fn storeFieldIndexFor(comptime C: type) usize {
            comptime {
                for (store_types, 0..) |StoreType, j| {
                    if (@hasDecl(StoreType, "store_kind") and
                        StoreType.store_kind == StoreKind.entity_store and
                        @hasDecl(StoreType, "Elem") and
                        StoreType.Elem == C)
                    {
                        return j;
                    }
                }
                @compileError("Component " ++ @typeName(C) ++ " not registered in Stores");
            }
        }

        pub fn Query(comptime Components: []const type) type {
            if (Components.len == 0) @compileError("Query requires at least one component type");

            const field_indices: [Components.len]usize = comptime blk: {
                var inds: [Components.len]usize = undefined;
                for (Components, 0..) |C, i| inds[i] = storeFieldIndexFor(C);
                break :blk inds;
            };

            const StorePtrs = comptime blk: {
                var ts: [Components.len]type = undefined;
                for (0..Components.len) |i| ts[i] = *store_types[field_indices[i]];
                break :blk @Tuple(&ts);
            };

            const Result = blk: {
                var names: [Components.len + 1][]const u8 = undefined;
                var result_types: [Components.len + 1]type = undefined;
                names[0] = "entity";
                result_types[0] = EntityIdType;
                inline for (Components, 0..) |C, i| {
                    names[i + 1] = std.fmt.comptimePrint("c{d}", .{i});
                    result_types[i + 1] = *C;
                }
                break :blk @Struct(.auto, null, &names, &result_types, &@splat(.{}));
            };

            return struct {
                const Q = @This();

                store_ptrs: StorePtrs,
                driver_ids: []const EntityIdType,
                driver_index: usize,
                driver_slot: usize,
                captured_versions: if (track_mutations) [Components.len]usize else void,

                /// True if any iterated store underwent a structural mutation since this
                /// iterator was created (runtime-safe builds only; always false otherwise).
                pub fn hasStructuralMutation(self: *const Q) bool {
                    if (comptime !track_mutations) return false;
                    inline for (0..Components.len) |i| {
                        const store = @field(self.store_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                        if (store.structuralVersion() != self.captured_versions[i]) return true;
                    }
                    return false;
                }

                pub fn next(self: *Q) ?Result {
                    if (comptime track_mutations) {
                        std.debug.assert(!self.hasStructuralMutation());
                    }
                    while (self.driver_index < self.driver_ids.len) {
                        const dense_idx = self.driver_index;
                        const eid = self.driver_ids[dense_idx];
                        self.driver_index += 1;

                        var res: Result = undefined;
                        res.entity = eid;

                        var all_present = true;
                        probe: inline for (0..Components.len) |i| {
                            const store = @field(self.store_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                            if (i == self.driver_slot) {
                                @field(res, std.fmt.comptimePrint("c{d}", .{i})) = &store.valuesMut()[dense_idx];
                            } else {
                                const ptr = store.getMut(eid) orelse {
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
        }

        /// Iterator that yields entities with ALL of `Include` and NONE of `Exclude`.
        /// Unregistered type or include/exclude overlap -> @compileError.
        pub fn QueryExclude(comptime Include: []const type, comptime Exclude: []const type) type {
            if (Include.len == 0) @compileError("QueryExclude requires at least one include component type");

            comptime {
                for (Include) |I| {
                    for (Exclude) |E| {
                        if (I == E) @compileError("Component " ++ @typeName(I) ++ " appears in both Include and Exclude");
                    }
                }
            }

            const include_field_indices: [Include.len]usize = comptime blk: {
                var inds: [Include.len]usize = undefined;
                for (Include, 0..) |C, i| inds[i] = storeFieldIndexFor(C);
                break :blk inds;
            };

            const exclude_field_indices: [Exclude.len]usize = comptime blk: {
                var inds: [Exclude.len]usize = undefined;
                for (Exclude, 0..) |C, i| inds[i] = storeFieldIndexFor(C);
                break :blk inds;
            };

            const IncludeStorePtrs = comptime blk: {
                var ts: [Include.len]type = undefined;
                for (0..Include.len) |i| ts[i] = *store_types[include_field_indices[i]];
                break :blk @Tuple(&ts);
            };

            const ExcludeStorePtrs = comptime blk: {
                var ts: [Exclude.len]type = undefined;
                for (0..Exclude.len) |i| ts[i] = *store_types[exclude_field_indices[i]];
                break :blk @Tuple(&ts);
            };

            const Result = blk: {
                var names: [Include.len + 1][]const u8 = undefined;
                var result_types: [Include.len + 1]type = undefined;
                names[0] = "entity";
                result_types[0] = EntityIdType;
                inline for (Include, 0..) |C, i| {
                    names[i + 1] = std.fmt.comptimePrint("c{d}", .{i});
                    result_types[i + 1] = *C;
                }
                break :blk @Struct(.auto, null, &names, &result_types, &@splat(.{}));
            };

            return struct {
                const Q = @This();

                store_ptrs: IncludeStorePtrs,
                exclude_ptrs: ExcludeStorePtrs,
                driver_ids: []const EntityIdType,
                driver_index: usize,
                driver_slot: usize,
                include_versions: if (track_mutations) [Include.len]usize else void,
                exclude_versions: if (track_mutations) [Exclude.len]usize else void,

                /// True if any included or excluded store underwent a structural mutation
                /// since this iterator was created (runtime-safe builds only).
                pub fn hasStructuralMutation(self: *const Q) bool {
                    if (comptime !track_mutations) return false;
                    inline for (0..Include.len) |i| {
                        const store = @field(self.store_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                        if (store.structuralVersion() != self.include_versions[i]) return true;
                    }
                    inline for (0..Exclude.len) |i| {
                        const store = @field(self.exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                        if (store.structuralVersion() != self.exclude_versions[i]) return true;
                    }
                    return false;
                }

                pub fn next(self: *Q) ?Result {
                    if (comptime track_mutations) {
                        std.debug.assert(!self.hasStructuralMutation());
                    }
                    while (self.driver_index < self.driver_ids.len) {
                        const dense_idx = self.driver_index;
                        const eid = self.driver_ids[dense_idx];
                        self.driver_index += 1;

                        var excluded = false;
                        exclude_probe: inline for (0..Exclude.len) |i| {
                            const store = @field(self.exclude_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                            if (store.contains(eid)) {
                                excluded = true;
                                break :exclude_probe;
                            }
                        }
                        if (excluded) continue;

                        var res: Result = undefined;
                        res.entity = eid;

                        var all_present = true;
                        probe: inline for (0..Include.len) |i| {
                            const store = @field(self.store_ptrs, std.fmt.comptimePrint("{d}", .{i}));
                            if (i == self.driver_slot) {
                                @field(res, std.fmt.comptimePrint("c{d}", .{i})) = &store.valuesMut()[dense_idx];
                            } else {
                                const ptr = store.getMut(eid) orelse {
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
        }
    };
}
