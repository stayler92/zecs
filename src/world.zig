const std = @import("std");
const builtin = @import("builtin");
const SparseSet = @import("store/sparse_set.zig").SparseSet;
const Singleton = @import("store/singleton.zig").Singleton;
const StoreKind = @import("store/store_kind.zig").StoreKind;
const constants = @import("entity/constants.zig");
const EntityIdType = constants.EntityIdType;
const GenerationType = constants.GenerationType;
pub const EntityRef = constants.EntityRef;
pub const EntityReserver = @import("entity/reserver.zig").EntityReserver;
const commands_mod = @import("command/commands.zig");
const group_mod = @import("group/group.zig");
const bundle_mod = @import("shared/bundle.zig");
const snapshot_mod = @import("snapshot.zig");
const log = @import("log.zig");

/// Shared zero-field struct. Used as the default `WorldConfig.groups` and for
/// `Commands(Empty)` (spawn/destroy-only command buffers).
pub const Empty = struct {};

/// Read-only view of `World`'s entity registry state for Save/Load serialization.
pub const EntityRegistryView = struct {
    next_entity: EntityIdType,
    generations: []const GenerationType,
    recycled: []const EntityIdType,
};

/// Errors returned by `World.loadEntityRegistry`.
pub const LoadEntityRegistryError = error{
    OutOfMemory,
    InvalidEntityRegistry,
};

/// Comptime configuration for `World(Config)`.
pub const WorldConfig = struct {
    stores: type,
    groups: type = Empty,
};

/// Returns an error message if `Stores` contains any field that is not a valid
/// `SparseSet(T)` or `Singleton(T)` (`store_kind`), else `null`.
pub fn validateStoresMessage(comptime Stores: type) ?[]const u8 {
    const info = @typeInfo(Stores);
    if (info != .@"struct" or info.@"struct".is_tuple) {
        return "WorldConfig.stores must be a non-tuple struct";
    }
    inline for (info.@"struct".field_names, info.@"struct".field_types) |fname, FType| {
        if (!isValidStoreType(FType)) {
            return "Stores field '" ++ fname ++ "' must be a SparseSet(T) or Singleton(T) declaring store_kind";
        }
    }
    return null;
}

/// Returns an error message if `field_name` is not an `.entity_store` field on `Stores`.
pub fn validateEntityStoreFieldMessage(comptime Stores: type, comptime field_name: []const u8) ?[]const u8 {
    if (!@hasField(Stores, field_name)) {
        return "World: unknown Stores field '" ++ field_name ++ "'";
    }
    const FType = @FieldType(Stores, field_name);
    if (!@hasDecl(FType, "store_kind") or FType.store_kind != StoreKind.entity_store) {
        return "World: Stores field '" ++ field_name ++ "' is not an entity store (SparseSet(T))";
    }
    return null;
}

fn isEventQueueType(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "is_event_queue") and T.is_event_queue,
        else => false,
    };
}

fn isValidStoreType(comptime FType: type) bool {
    switch (@typeInfo(FType)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return false,
    }
    if (!@hasDecl(FType, "store_kind")) return false;
    if (@TypeOf(FType.store_kind) != StoreKind) return false;
    return switch (FType.store_kind) {
        .entity_store => @hasDecl(FType, "empty") and @hasDecl(FType, "deinit") and @hasDecl(FType, "Elem"),
        .singleton => @hasDecl(FType, "init") and @hasDecl(FType, "deinit") and @hasDecl(FType, "Elem"),
    };
}

/// Pure-data ECS world container.
///
/// Owns entity registry state (`next_entity`, `recycled`, `generations`),
/// uniform component/singleton `stores`, and value-typed `groups` metadata.
/// Contains zero self-referential pointers: `World(Config).init(allocator)`
/// returns by value and can be moved freely before external borrows are taken.
pub fn World(comptime config: WorldConfig) type {
    const Stores = config.stores;
    const Groups = config.groups;

    if (comptime validateStoresMessage(Stores)) |msg| {
        @compileError(msg);
    }
    comptime group_mod.validateGroups(Stores, Groups);

    const stores_info = @typeInfo(Stores).@"struct";
    const group_count = @typeInfo(Groups).@"struct".field_names.len;
    const State = group_mod.GroupState(Stores, Groups);

    return struct {
        const Self = @This();
        pub const Config = config;
        pub const StoresType = Stores;
        pub const GroupsType = Groups;

        stores: Stores,
        groups: State,
        allocator: std.mem.Allocator,
        next_entity: EntityIdType,
        recycled: std.ArrayList(EntityIdType),
        /// Per-id generation counter. Index aligns with entity id.
        /// Bumped on `destroyEntity` to invalidate stale `EntityRef`s.
        generations: std.ArrayList(GenerationType),
        /// Lock-free atomic reservation state for deferred `Commands.spawn()`.
        /// Internal slices are empty outside active reservation windows so
        /// `World` remains unpinned and movable by value.
        reserver_state: EntityReserver,
        reservations_active: bool,

        /// Construct a live `World` by value with zero internal pointers.
        pub fn init(allocator: std.mem.Allocator) Self {
            var stores: Stores = undefined;
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                @field(stores, fname) = switch (FType.store_kind) {
                    .entity_store => FType.empty,
                    .singleton => FType.init(allocator),
                };
            }
            log.info(.world, "World.init: {d} stores, {d} groups", .{
                stores_info.field_names.len,
                group_count,
            });
            return .{
                .stores = stores,
                .groups = .{},
                .allocator = allocator,
                .next_entity = 0,
                .recycled = .empty,
                .generations = .empty,
                .reserver_state = .empty,
                .reservations_active = false,
            };
        }

        pub fn deinit(self: *Self) void {
            log.info(.world, "World.deinit: next_entity={d}, recycled={d}", .{
                self.next_entity,
                self.recycled.items.len,
            });
            self.recycled.deinit(self.allocator);
            self.generations.deinit(self.allocator);
            inline for (stores_info.field_names) |fname| {
                @field(self.stores, fname).deinit(self.allocator);
            }
        }

        fn logStaleEntity(
            self: *const Self,
            comptime op_name: []const u8,
            entity_ref: EntityRef,
        ) void {
            if (!log.isEnabled(.warn, .world)) return;
            const gens = self.generations.items;
            if (entity_ref.id >= gens.len) {
                const reason = if (self.reservations_active) "uncommitted_or_out_of_bounds" else "out_of_bounds";
                log.warn(.world, "{s}: stale entity id={d} gen={d} ({s}, next_entity={d})", .{
                    op_name,
                    entity_ref.id,
                    entity_ref.gen,
                    reason,
                    gens.len,
                });
            } else if ((entity_ref.gen & 1) == 1) {
                log.warn(.world, "{s}: stale entity id={d} gen={d} (odd_dead_handle, current_gen={d})", .{
                    op_name,
                    entity_ref.id,
                    entity_ref.gen,
                    gens[entity_ref.id],
                });
            } else {
                const cur = gens[entity_ref.id];
                if ((cur & 1) == 1) {
                    log.warn(.world, "{s}: stale entity id={d} gen={d} (destroyed, current_gen={d})", .{
                        op_name,
                        entity_ref.id,
                        entity_ref.gen,
                        cur,
                    });
                } else {
                    log.warn(.world, "{s}: stale entity id={d} gen={d} (recycled_aba, current_gen={d})", .{
                        op_name,
                        entity_ref.id,
                        entity_ref.gen,
                        cur,
                    });
                }
            }
        }

        // -------------------------------------------------------------------
        // Entity lifecycle & atomic reservations
        // -------------------------------------------------------------------

        /// Allocate a new entity immediately, reusing recycled IDs when available.
        /// Live entities always carry even generations (`0, 2, 4, ...`).
        pub fn createEntity(self: *Self) !EntityRef {
            std.debug.assert(!self.reservations_active);
            if (self.recycled.items.len > 0) {
                const id = self.recycled.pop().?;
                std.debug.assert((self.generations.items[id] & 1) == 1);
                self.generations.items[id] +%= 1;
                const gen = self.generations.items[id];
                log.debug(.world, "World.createEntity: reused id={d} gen={d} (recycled_remaining={d})", .{
                    id,
                    gen,
                    self.recycled.items.len,
                });
                return .{ .id = id, .gen = gen };
            }
            if (self.next_entity >= std.math.maxInt(EntityIdType)) {
                log.warn(.world, "World.createEntity: entity limit reached ({d})", .{self.next_entity});
                return error.TooManyEntities;
            }
            const id = self.next_entity;
            try self.generations.append(self.allocator, 0);
            self.next_entity += 1;
            log.debug(.world, "World.createEntity: fresh id={d} gen=0 (next_entity={d})", .{
                id,
                self.next_entity,
            });
            return .{ .id = id, .gen = 0 };
        }

        /// Create a new entity and attach every component declared in `bundle` in one call.
        ///
        /// `bundle` may be `.{}` (0-component spawn) or a struct literal with named fields
        /// matching entity stores on `World`. Component values accept both typed structs and
        /// runtime anonymous struct literals, filling defaulted fields automatically.
        ///
        /// Strong OOM rollback: if any component insertion fails (e.g. `OutOfMemory`),
        /// all previously inserted components are removed, `FullOwning` groups are unpacked,
        /// and the entity slot (fresh or recycled) is restored to its pre-call state.
        pub fn spawn(self: *Self, bundle: anytype) !EntityRef {
            const Bundle = @TypeOf(bundle);
            comptime bundle_mod.validateBundleStruct(Bundle, "World.spawn");
            const b_info = @typeInfo(Bundle).@"struct";
            inline for (b_info.field_names) |fname| {
                comptime validateEntityStoreFieldName(fname);
            }

            if (comptime b_info.field_names.len == 0) {
                return self.createEntity();
            }

            const was_recycled = self.recycled.items.len > 0;
            const entity_ref = try self.createEntity();
            errdefer {
                self.clearEntityComponents(entity_ref.id);
                if (was_recycled) {
                    self.generations.items[entity_ref.id] -%= 1;
                    self.recycled.appendAssumeCapacity(entity_ref.id);
                } else {
                    self.next_entity -= 1;
                    _ = self.generations.pop();
                }
            }

            inline for (b_info.field_names) |fname| {
                const Elem = @FieldType(Stores, fname).Elem;
                const value = bundle_mod.coerceComponent(Elem, @field(bundle, fname));
                try self.insertEntityComponentByName(entity_ref.id, fname, value);
            }

            return entity_ref;
        }

        /// Atomic destroy: unpack/clear components across all entity stores,
        /// bump generation from even (live) to odd (dead), and recycle the ID.
        /// Idempotent on stale refs.
        pub fn destroyEntity(self: *Self, ref_to_destroy: EntityRef) !void {
            std.debug.assert(!self.reservations_active);
            if (!self.isAlive(ref_to_destroy)) {
                self.logStaleEntity("World.destroyEntity", ref_to_destroy);
                return;
            }
            try self.recycled.ensureUnusedCapacity(self.allocator, 1);
            self.clearEntityComponents(ref_to_destroy.id);
            std.debug.assert((self.generations.items[ref_to_destroy.id] & 1) == 0);
            self.generations.items[ref_to_destroy.id] +%= 1;
            self.recycled.appendAssumeCapacity(ref_to_destroy.id);
            log.debug(.world, "World.destroyEntity: destroyed id={d} gen={d}->{d} (recycled={d})", .{
                ref_to_destroy.id,
                ref_to_destroy.gen,
                self.generations.items[ref_to_destroy.id],
                self.recycled.items.len,
            });
        }

        /// Destroy all live entities in O(next_entity + stores) time:
        /// clears every `.entity_store` retaining capacity, resets every
        /// `FullOwning` group size to `0` with synchronized structural versions
        /// (zero drift), transitions every live even generation to odd, and
        /// recycles all slots so stale `EntityRef`s remain invalid across resets.
        /// Leaves all `.singleton` stores untouched.
        ///
        /// OOM-safe: preallocates `recycled` capacity before mutating any state.
        pub fn clearEntities(self: *Self) std.mem.Allocator.Error!void {
            std.debug.assert(!self.reservations_active);
            const total: usize = @intCast(self.next_entity);
            try self.recycled.ensureTotalCapacity(self.allocator, total);

            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime FType.store_kind == StoreKind.entity_store) {
                    @field(self.stores, fname).clearRetainingCapacity();
                }
            }
            self.groups.resetAll(&self.stores);

            self.recycled.clearRetainingCapacity();
            var cleared_live: usize = 0;
            var remaining: usize = total;
            while (remaining > 0) {
                remaining -= 1;
                const id: EntityIdType = @intCast(remaining);
                if ((self.generations.items[id] & 1) == 0) {
                    self.generations.items[id] +%= 1;
                    cleared_live += 1;
                }
                self.recycled.appendAssumeCapacity(id);
            }
            log.info(.world, "World.clearEntities: destroyed {d} live entities ({d} total recycled)", .{
                cleared_live,
                total,
            });
        }

        /// Destroy every entity currently present in entity store `field`, unpacking
        /// any `FullOwning` groups, clearing all components of each destroyed entity
        /// across all stores, bumping generations even -> odd, and recycling their IDs.
        /// Non-matching entities and all `.singleton` stores remain untouched.
        ///
        /// OOM-safe: preallocates `recycled` capacity before mutating any state.
        pub fn destroyAllInStore(self: *Self, comptime field: anytype) std.mem.Allocator.Error!void {
            std.debug.assert(!self.reservations_active);
            const name = comptime resolveEntityStoreField(field);
            const store = &@field(self.stores, name);
            const n = store.count();
            if (n == 0) return;

            try self.recycled.ensureUnusedCapacity(self.allocator, n);

            var destroyed: usize = 0;
            while (store.count() > 0) {
                const eid = store.entities()[store.count() - 1];
                if (self.ref(eid)) |entity_ref| {
                    self.clearEntityComponents(entity_ref.id);
                    std.debug.assert((self.generations.items[entity_ref.id] & 1) == 0);
                    self.generations.items[entity_ref.id] +%= 1;
                    self.recycled.appendAssumeCapacity(entity_ref.id);
                    destroyed += 1;
                } else {
                    // Defensive guard if an unmediated raw store insert left a non-live ID.
                    self.removeEntityComponentByName(eid, name);
                }
            }
            log.info(.world, "World.destroyAllInStore(.{s}): destroyed {d} entities", .{ name, destroyed });
        }

        /// Clear every `Singleton(EventQueue(T))` store on `World` retaining capacity.
        /// Non-event `Singleton` resources and `.entity_store` stores are untouched.
        pub fn clearEventQueues(self: *Self) void {
            var total_cleared: usize = 0;
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime FType.store_kind == StoreKind.singleton and isEventQueueType(FType.Elem)) {
                    const q = @field(self.stores, fname).getMut();
                    total_cleared += q.len();
                    q.clearRetainingCapacity();
                }
            }
            if (total_cleared > 0) {
                log.debug(.world, "World.clearEventQueues: cleared {d} queued events", .{total_cleared});
            }
        }

        pub fn isAlive(self: *const Self, entity_ref: EntityRef) bool {
            return constants.isAliveSlice(self.generations.items, entity_ref);
        }

        pub fn deref(self: *const Self, entity_ref: EntityRef) ?EntityIdType {
            return if (self.isAlive(entity_ref)) entity_ref.id else null;
        }

        /// Resolve a raw `EntityIdType` to its live generational `EntityRef`, or
        /// `null` if `id` is out of bounds or currently dead/recycled.
        pub fn ref(self: *const Self, id: EntityIdType) ?EntityRef {
            return constants.refOfSlice(self.generations.items, id);
        }

        /// Return a read-only view of the entity registry (`next_entity`,
        /// `generations`, `recycled`) for Save/Load serialization without
        /// exposing mutable internals.
        pub fn entityRegistry(self: *const Self) EntityRegistryView {
            return .{
                .next_entity = self.next_entity,
                .generations = self.generations.items,
                .recycled = self.recycled.items,
            };
        }

        /// Validate and install an external entity registry (`generations` and
        /// optional `recycled` stack) for Save/Load deserialization.
        ///
        /// Before mutating any state:
        /// - Asserts `!self.reservations_active` in runtime-safe builds.
        /// - Rejects `gens.len > std.math.maxInt(EntityIdType)` (reserving `EMPTY`).
        /// - When `maybe_recycled` is provided, verifies it forms an exact
        ///   bijection with every odd-generation (dead) slot in `gens` (in-bounds,
        ///   odd generation, no duplicates, no missing odd slots).
        /// - Reserves `self.generations` and `self.recycled` capacities atomically.
        ///
        /// On success, clears all `.entity_store` fields retaining capacity,
        /// resets all `FullOwning` groups to size `0` with synchronized versions
        /// (zero drift), installs the loaded registry, and leaves all `.singleton`
        /// stores untouched. Callers can then bulk-insert saved component stores
        /// and invoke `world.syncGroups()`.
        ///
        /// When `maybe_recycled` is `null`, `recycled` is deterministically
        /// reconstructed in reverse ID order (matching `clearEntities()`, so the
        /// lowest dead IDs are reused first).
        pub fn loadEntityRegistry(
            self: *Self,
            gens: []const GenerationType,
            maybe_recycled: ?[]const EntityIdType,
        ) LoadEntityRegistryError!void {
            std.debug.assert(!self.reservations_active);
            if (gens.len > std.math.maxInt(EntityIdType)) {
                log.warn(.world, "World.loadEntityRegistry: generations len {d} exceeds max entity limit", .{gens.len});
                return error.InvalidEntityRegistry;
            }

            var odd_count: usize = 0;
            for (gens) |g| {
                if ((g & 1) == 1) odd_count += 1;
            }

            if (maybe_recycled) |rec| {
                if (rec.len != odd_count) {
                    log.warn(.world, "World.loadEntityRegistry: recycled len {d} != odd generation count {d}", .{
                        rec.len,
                        odd_count,
                    });
                    return error.InvalidEntityRegistry;
                }
                if (rec.len > 0) {
                    const stack_bit_limit = 8192;
                    if (gens.len <= stack_bit_limit) {
                        var seen: [stack_bit_limit / 64]u64 = @splat(0);
                        for (rec) |id| {
                            if (id >= gens.len or (gens[id] & 1) == 0) {
                                return error.InvalidEntityRegistry;
                            }
                            const word_idx: usize = @intCast(id >> 6);
                            const mask: u64 = @as(u64, 1) << @as(u6, @intCast(id & 63));
                            if ((seen[word_idx] & mask) != 0) {
                                return error.InvalidEntityRegistry;
                            }
                            seen[word_idx] |= mask;
                        }
                    } else {
                        var seen = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, gens.len);
                        defer seen.deinit(self.allocator);
                        for (rec) |id| {
                            if (id >= gens.len or (gens[id] & 1) == 0) {
                                return error.InvalidEntityRegistry;
                            }
                            const idx: usize = @intCast(id);
                            if (seen.isSet(idx)) {
                                return error.InvalidEntityRegistry;
                            }
                            seen.set(idx);
                        }
                    }
                }
            }

            // Reserve phase: all fallible allocations before any logical mutation.
            try self.generations.ensureTotalCapacity(self.allocator, gens.len);
            try self.recycled.ensureTotalCapacity(self.allocator, odd_count);

            // Commit phase: infallible.
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime FType.store_kind == StoreKind.entity_store) {
                    @field(self.stores, fname).clearRetainingCapacity();
                }
            }
            self.groups.resetAll(&self.stores);

            self.generations.items.len = gens.len;
            if (gens.len > 0 and self.generations.items.ptr != gens.ptr) {
                std.mem.copyForwards(GenerationType, self.generations.items, gens);
            }
            self.next_entity = @intCast(gens.len);

            if (maybe_recycled) |rec| {
                self.recycled.items.len = rec.len;
                if (rec.len > 0 and self.recycled.items.ptr != rec.ptr) {
                    std.mem.copyForwards(EntityIdType, self.recycled.items, rec);
                }
            } else {
                self.recycled.clearRetainingCapacity();
                var remaining: usize = gens.len;
                while (remaining > 0) {
                    remaining -= 1;
                    const id: EntityIdType = @intCast(remaining);
                    if ((self.generations.items[id] & 1) == 1) {
                        self.recycled.appendAssumeCapacity(id);
                    }
                }
            }

            log.info(.world, "World.loadEntityRegistry: loaded next_entity={d}, recycled={d} (explicit={any})", .{
                self.next_entity,
                self.recycled.items.len,
                maybe_recycled != null,
            });
        }

        /// Open (or reuse an open) lock-free entity reservation window and
        /// return the `*EntityReserver` handle for concurrent `Commands.spawn()`.
        pub fn beginReservations(self: *Self) *EntityReserver {
            if (!self.reservations_active) {
                log.debug(.world, "World.beginReservations: next_entity={d}, recycled={d}", .{
                    self.next_entity,
                    self.recycled.items.len,
                });
                self.reserver_state.begin(self.recycled.items, self.generations.items, self.next_entity);
                self.reservations_active = true;
            }
            return &self.reserver_state;
        }

        /// Alias for `beginReservations()` for ergonomic `cmds.spawn(world.reserver())`.
        pub fn reserver(self: *Self) *EntityReserver {
            return self.beginReservations();
        }

        /// Reserve one `EntityRef` atomically (opens a reservation window if needed).
        pub fn reserveEntity(self: *Self) error{TooManyEntities}!EntityRef {
            return self.beginReservations().reserve();
        }

        /// Commit all outstanding atomic entity reservations into `World`.
        pub fn commitReservations(self: *Self) std.mem.Allocator.Error!void {
            if (!self.reservations_active) return;
            const old_next = self.next_entity;
            const old_recycled = self.recycled.items.len;
            try self.reserver_state.commit(
                self.allocator,
                &self.recycled,
                &self.generations,
                &self.next_entity,
            );
            self.reservations_active = false;
            log.debug(.world, "World.commitReservations: next_entity={d}->{d}, recycled={d}->{d}", .{
                old_next,
                self.next_entity,
                old_recycled,
                self.recycled.items.len,
            });
        }

        // -------------------------------------------------------------------
        // Field-tag addressed component helpers (O(1) comptime group maintenance)
        // -------------------------------------------------------------------

        fn validateEntityStoreFieldName(comptime name: []const u8) void {
            if (comptime validateEntityStoreFieldMessage(Stores, name)) |msg| {
                @compileError(msg);
            }
        }

        fn resolveEntityStoreField(comptime field: anytype) []const u8 {
            const name = @tagName(field);
            comptime validateEntityStoreFieldName(name);
            return name;
        }

        fn ComponentPtrReturn(comptime SelfPtr: type, comptime field: anytype) type {
            const ptr_info = @typeInfo(SelfPtr);
            if (ptr_info != .pointer or ptr_info.pointer.child != Self) {
                @compileError("World.getComponent expects *World or *const World");
            }
            const name = resolveEntityStoreField(field);
            const Elem = @FieldType(Stores, name).Elem;
            return if (ptr_info.pointer.attrs.@"const") ?*const Elem else ?*Elem;
        }

        /// Stale-checked component insert addressed by comptime field tag (e.g. `.pos`).
        /// Maintains any owning `FullOwning` group in O(1).
        pub fn addComponent(
            self: *Self,
            entity_ref: EntityRef,
            comptime field: anytype,
            value: @FieldType(Stores, resolveEntityStoreField(field)).Elem,
        ) !void {
            const name = comptime resolveEntityStoreField(field);
            if (!self.isAlive(entity_ref)) {
                self.logStaleEntity("World.addComponent(." ++ name ++ ")", entity_ref);
                return error.StaleEntity;
            }
            try self.insertEntityComponent(entity_ref.id, field, value);
        }

        /// Stale-checked component removal addressed by comptime field tag (e.g. `.pos`).
        /// Unpacks from any owning `FullOwning` group in O(1). No-op if ref is stale.
        pub fn removeComponent(
            self: *Self,
            entity_ref: EntityRef,
            comptime field: anytype,
        ) void {
            const name = comptime resolveEntityStoreField(field);
            if (!self.isAlive(entity_ref)) {
                self.logStaleEntity("World.removeComponent(." ++ name ++ ")", entity_ref);
                return;
            }
            self.removeEntityComponentByName(entity_ref.id, name);
        }

        /// Stale-checked component lookup addressed by comptime field tag (e.g. `.pos`).
        /// Preserves receiver constness: `*World` -> `?*T`, `*const World` -> `?*const T`.
        pub fn getComponent(
            self: anytype,
            entity_ref: EntityRef,
            comptime field: anytype,
        ) ComponentPtrReturn(@TypeOf(self), field) {
            const name = comptime resolveEntityStoreField(field);
            if (!self.isAlive(entity_ref)) return null;
            const ptr_info = @typeInfo(@TypeOf(self)).pointer;
            if (comptime ptr_info.attrs.@"const") {
                return @field(self.stores, name).get(entity_ref.id);
            } else {
                return @field(self.stores, name).getMut(entity_ref.id);
            }
        }

        /// Remove `id` from every declared entity store (`.entity_store`),
        /// unpacking any `FullOwning` groups cleanly. Singletons are never touched.
        pub fn clearEntityComponents(self: *Self, id: EntityIdType) void {
            inline for (stores_info.field_names, stores_info.field_types) |fname, FType| {
                if (comptime FType.store_kind == StoreKind.entity_store) {
                    self.removeEntityComponentByName(id, fname);
                }
            }
        }

        pub fn insertEntityComponent(
            self: *Self,
            id: EntityIdType,
            comptime field: anytype,
            value: @FieldType(Stores, resolveEntityStoreField(field)).Elem,
        ) !void {
            const name = comptime resolveEntityStoreField(field);
            try self.insertEntityComponentByName(id, name, value);
        }

        pub fn insertEntityComponentByName(
            self: *Self,
            id: EntityIdType,
            comptime name: []const u8,
            value: @FieldType(Stores, name).Elem,
        ) !void {
            log.trace(.world, "World.insertComponent(.{s}): entity={d}", .{ name, id });
            try @field(self.stores, name).insert(self.allocator, id, value);
            if (comptime group_mod.findGroupForField(Groups, name)) |gi| {
                self.groups.packEntity(&self.stores, gi, name, id);
            }
        }

        pub fn removeEntityComponentByName(
            self: *Self,
            id: EntityIdType,
            comptime name: []const u8,
        ) void {
            if (comptime group_mod.findGroupForField(Groups, name)) |gi| {
                self.groups.unpackEntity(&self.stores, gi, name, id);
                const removed = @field(self.stores, name).remove(id);
                self.groups.recordGroupVersions(&self.stores, gi);
                if (removed) {
                    log.trace(.world, "World.removeComponent(.{s}): removed entity={d}", .{ name, id });
                }
            } else {
                const removed = @field(self.stores, name).remove(id);
                if (removed) {
                    log.trace(.world, "World.removeComponent(.{s}): removed entity={d}", .{ name, id });
                }
            }
        }

        /// Commit any open entity reservations and replay all deferred structural
        /// operations from `*Commands(SubsetStores)` in exact emission order,
        /// maintaining `FullOwning` groups and resetting `cmds` retaining capacity.
        pub fn flushCommands(self: *Self, cmds: anytype) !void {
            const ptr_info = @typeInfo(@TypeOf(cmds));
            if (ptr_info != .pointer or ptr_info.pointer.attrs.@"const") {
                @compileError("World.flushCommands expects a mutable pointer *Commands(SubsetStores)");
            }
            const CmdsType = ptr_info.pointer.child;
            if (!@hasDecl(CmdsType, "is_commands") or !CmdsType.is_commands) {
                @compileError("World.flushCommands expects *Commands(SubsetStores)");
            }
            comptime commands_mod.validateFlushCompatibility(Stores, CmdsType.StoresType);

            try self.commitReservations();

            if (cmds.ops.items.len > 0) {
                log.debug(.world, "World.flushCommands: replaying {d} ops ({d} payload bytes)", .{
                    cmds.ops.items.len,
                    cmds.payload.items.len,
                });
            }

            const sub_info = @typeInfo(CmdsType.StoresType).@"struct";
            for (cmds.ops.items) |op| {
                switch (op.kind) {
                    .destroy => {
                        log.trace(.world, "World.flushCommands: replay .destroy id={d} gen={d}", .{
                            op.entity.id,
                            op.entity.gen,
                        });
                        try self.destroyEntity(op.entity);
                    },
                    .add => {
                        if (!self.isAlive(op.entity)) {
                            self.logStaleEntity("World.flushCommands(.add)", op.entity);
                            continue;
                        }
                        dispatch_add: {
                            inline for (sub_info.field_names, sub_info.field_types, 0..) |fname, FType, idx| {
                                if (comptime FType.store_kind == StoreKind.entity_store) {
                                    if (op.field_idx == idx) {
                                        const Elem = FType.Elem;
                                        var val: Elem = undefined;
                                        if (comptime @sizeOf(Elem) > 0) {
                                            const bytes = cmds.payload.items[op.payload_offset .. op.payload_offset + @sizeOf(Elem)];
                                            @memcpy(std.mem.asBytes(&val), bytes);
                                        }
                                        log.trace(.world, "World.flushCommands: replay .add(.{s}) id={d} gen={d}", .{
                                            fname,
                                            op.entity.id,
                                            op.entity.gen,
                                        });
                                        try self.insertEntityComponentByName(op.entity.id, fname, val);
                                        break :dispatch_add;
                                    }
                                }
                            }
                        }
                    },
                    .remove => {
                        if (!self.isAlive(op.entity)) {
                            self.logStaleEntity("World.flushCommands(.remove)", op.entity);
                            continue;
                        }
                        dispatch_remove: {
                            inline for (sub_info.field_names, sub_info.field_types, 0..) |fname, FType, idx| {
                                if (comptime FType.store_kind == StoreKind.entity_store) {
                                    if (op.field_idx == idx) {
                                        log.trace(.world, "World.flushCommands: replay .remove(.{s}) id={d} gen={d}", .{
                                            fname,
                                            op.entity.id,
                                            op.entity.gen,
                                        });
                                        self.removeEntityComponentByName(op.entity.id, fname);
                                        break :dispatch_remove;
                                    }
                                }
                            }
                        }
                    },
                }
            }

            cmds.clearRetainingCapacity();
        }

        // -------------------------------------------------------------------
        // FullOwning group views, clear, drift check, and explicit sync
        // -------------------------------------------------------------------

        /// Return the packed member count of a declared `FullOwning` group.
        /// Accepts both `*World` and `*const World`.
        /// In runtime-safe builds, asserts no owned store was structurally
        /// mutated outside `World` without calling `syncGroups()`.
        pub fn groupSize(self: *const Self, comptime group: anytype) usize {
            const name = @tagName(group);
            const gi = comptime group_mod.findGroupIndexByName(Groups, name) orelse {
                @compileError("groupSize: unknown group '" ++ name ++ "'");
            };
            self.groups.assertNoGroupDrift(&self.stores, gi);
            return self.groups.groupSizePtr(gi).*;
        }

        /// Temporary view over a declared full-owning group.
        /// In runtime-safe builds, asserts no owned store was structurally
        /// mutated outside `World` without calling `syncGroups()`.
        pub fn groupView(self: *Self, comptime group: anytype) group_mod.FullOwningGroup(Stores, Groups, group) {
            const name = @tagName(group);
            const gi = comptime group_mod.findGroupIndexByName(Groups, name) orelse {
                @compileError("groupView: unknown group '" ++ name ++ "'");
            };
            self.groups.assertNoGroupDrift(&self.stores, gi);
            return .{
                .stores = &self.stores,
                .size_ptr = self.groups.groupSizePtr(gi),
            };
        }

        /// Returns true in runtime-safe builds if any owned store of `group`
        /// drifted via unmediated raw `SparseSet` structural mutation.
        pub fn hasGroupDrift(self: *const Self, comptime group: anytype) bool {
            const name = @tagName(group);
            const gi = comptime group_mod.findGroupIndexByName(Groups, name) orelse {
                @compileError("hasGroupDrift: unknown group '" ++ name ++ "'");
            };
            return self.groups.hasGroupDrift(&self.stores, gi);
        }

        /// Clear every owned store of a named group (retaining capacity) and reset its size to 0.
        pub fn clearGroup(self: *Self, comptime group: anytype) void {
            const name = @tagName(group);
            const gi = comptime group_mod.findGroupIndexByName(Groups, name) orelse {
                @compileError("clearGroup: unknown group '" ++ name ++ "'");
            };
            const prev_size = self.groups.groupSizePtr(gi).*;
            self.groups.clearGroup(&self.stores, gi);
            log.info(.world, "World.clearGroup(.{s}): cleared (prev_size={d})", .{ name, prev_size });
        }

        /// Reconcile all `FullOwning` groups in linear time after intentional
        /// bulk raw `SparseSet` loads (e.g. deserialization / level load).
        pub fn syncGroups(self: *Self) void {
            log.info(.world, "World.syncGroups: reconciling {d} groups", .{group_count});
            self.groups.syncAll(&self.stores);
        }

        /// Return an unmanaged, dense-only `Snapshot` type tailored to this `World`.
        ///
        /// - Default `MyWorld.Snapshot(.{})` captures the entity registry, all
        ///   `.entity_store` fields in exact dense order, and all `FullOwning`
        ///   group sizes, while excluding all `.singleton` fields.
        /// - `.singletons = .{ .game_state, ... }` opts in POD `.singleton` fields
        ///   (comptime-checked to reject `deinit`-declaring types).
        /// - `.exclude_stores = .{ .cache, ... }` opts out derived `.entity_store`
        ///   fields (cleared retaining capacity on `restore`; partial `FullOwning`
        ///   group splits are rejected at compile time).
        pub fn Snapshot(comptime options: anytype) type {
            return snapshot_mod.WorldSnapshot(Self, options);
        }
    };
}

// ====================================================================
// TESTS
// ====================================================================

const testing = std.testing;
const FullOwning = group_mod.FullOwning;
const MergeStructs = @import("shared/merge_structs.zig").MergeStructs;

const Health = i32;
const Speed = f32;
const Armor = bool;
const Pos = struct { x: f32, y: f32 };
const Vel = struct { dx: f32, dy: f32 };

const TestStores = struct {
    health: SparseSet(Health),
    speed: SparseSet(Speed),
    armor: SparseSet(Armor),
};

const TestWorld = World(.{ .stores = TestStores });

const GroupStores = struct {
    pos: SparseSet(Pos),
    vel: SparseSet(Vel),
    orphan: SparseSet(i32),
};

const MoverGroups = struct {
    movers: FullOwning(.{ .pos, .vel }),
};

const GroupWorld = World(.{ .stores = GroupStores, .groups = MoverGroups });
const EmptyGroupWorld = World(.{ .stores = GroupStores });

fn assertPrefixAligned(world: *GroupWorld, expect_size: usize) !void {
    const view = world.groupView(.movers);
    try testing.expectEqual(expect_size, view.size());
    const g = view.groupSlice();
    try testing.expectEqual(expect_size, g.entities.len);
    try testing.expectEqual(expect_size, g.pos.len);
    try testing.expectEqual(expect_size, g.vel.len);
    for (0..expect_size) |i| {
        try testing.expectEqual(g.entities[i], world.stores.pos.entities()[i]);
        try testing.expectEqual(g.entities[i], world.stores.vel.entities()[i]);
    }
}

test "World - uniform Stores validation rejects non-store fields" {
    const BadStores = struct {
        pos: SparseSet(Pos),
        raw_list: std.ArrayList(u32),
    };
    const msg = comptime validateStoresMessage(BadStores);
    try testing.expect(msg != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "raw_list") != null);
    try testing.expect(std.mem.indexOf(u8, msg.?, "SparseSet") != null);

    const ValidStores = struct {
        pos: SparseSet(Pos),
        score: Singleton(u32),
    };
    try testing.expect(comptime validateStoresMessage(ValidStores) == null);
}

test "World - field-tag validation rejects singleton and unknown fields" {
    const Stores = struct {
        pos: SparseSet(Pos),
        score: Singleton(u32),
    };
    try testing.expect(comptime validateEntityStoreFieldMessage(Stores, "pos") == null);
    try testing.expect(comptime validateEntityStoreFieldMessage(Stores, "score") != null);
    try testing.expect(comptime validateEntityStoreFieldMessage(Stores, "missing") != null);
}

test "World - unpinned value initialization survives return by value with groups intact" {
    const Helper = struct {
        fn makeWorld(alloc: std.mem.Allocator) GroupWorld {
            return GroupWorld.init(alloc);
        }
    };

    var world = Helper.makeWorld(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 3, .y = 4 });
    try world.addComponent(e, .vel, .{ .dx = 1, .dy = 2 });

    try assertPrefixAligned(&world, 1);
    const g = world.groupView(.movers).groupSlice();
    try testing.expectEqual(e.id, g.entities[0]);
    try testing.expectEqual(@as(f32, 3), g.pos[0].x);
    try testing.expectEqual(@as(f32, 2), g.vel[0].dy);
}

test "World - MergeStructs composes disjoint store structs for World" {
    const SimStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
    };
    const RenderStores = struct {
        tint: SparseSet(u32),
        frame_count: Singleton(struct { n: u64 = 0 }),
    };
    const ClientStores = MergeStructs(.{ SimStores, RenderStores });
    const ClientWorld = World(.{ .stores = ClientStores, .groups = MoverGroups });

    var world = ClientWorld.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 1, .y = 2 });
    try world.addComponent(e, .vel, .{ .dx = 3, .dy = 4 });
    try world.addComponent(e, .tint, 0xff00ff);
    world.stores.frame_count.getMut().n += 1;

    try testing.expectEqual(@as(usize, 1), world.groupView(.movers).size());
    try testing.expectEqual(@as(u32, 0xff00ff), world.getComponent(e, .tint).?.*);
    try testing.expectEqual(@as(u64, 1), world.stores.frame_count.get().n);
}

test "World - createEntity returns sequential IDs at generation 0" {
    var world = TestWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();

    try testing.expectEqual(@as(EntityIdType, 0), e0.id);
    try testing.expectEqual(@as(EntityIdType, 1), e1.id);
    try testing.expectEqual(@as(EntityIdType, 2), e2.id);
    try testing.expectEqual(@as(GenerationType, 0), e0.gen);
    try testing.expectEqual(@as(GenerationType, 0), e1.gen);
    try testing.expectEqual(@as(GenerationType, 0), e2.gen);
}

test "World - destroyEntity transitions even -> odd -> even, rejects forged odd handles, and ref() tracks liveness" {
    var world = TestWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try testing.expectEqual(@as(GenerationType, 0), e0.gen);
    try testing.expect(world.isAlive(e0));
    try testing.expectEqual(e0, world.ref(e0.id).?);
    try testing.expectEqual(e1, world.ref(e1.id).?);
    try testing.expect(world.ref(999) == null);

    try world.destroyEntity(e0);
    try testing.expect(!world.isAlive(e0));
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e0.id]);
    // Forged odd handle matching the dead slot's generation MUST still be rejected
    try testing.expect(!world.isAlive(.{ .id = e0.id, .gen = 1 }));
    try testing.expect(world.deref(.{ .id = e0.id, .gen = 1 }) == null);
    try testing.expect(!world.isAlive(EntityRef.invalid));
    try testing.expect(world.ref(e0.id) == null);
    try testing.expect(world.ref(e1.id) != null);
    try world.destroyEntity(e0); // idempotent

    const recycled = try world.createEntity();
    try testing.expectEqual(e0.id, recycled.id);
    try testing.expectEqual(@as(GenerationType, 2), recycled.gen);
    try testing.expect(world.isAlive(recycled));
    try testing.expect(!world.isAlive(e0));
    try testing.expectEqual(recycled, world.ref(recycled.id).?);
    try testing.expect(!world.isAlive(.{ .id = 999, .gen = 0 }));
}

test "World - field-tag addComponent, removeComponent, getComponent enforce liveness and constness" {
    var world = TestWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    try world.addComponent(e0, .health, 50);
    try testing.expectEqual(@as(Health, 50), world.getComponent(e0, .health).?.*);

    // Mutable pointer via *World
    world.getComponent(e0, .health).?.* = 64;
    // Const pointer via *const World
    const const_world: *const TestWorld = &world;
    const const_ptr = const_world.getComponent(e0, .health).?;
    try testing.expectEqual(*const Health, @TypeOf(const_ptr));
    try testing.expectEqual(@as(Health, 64), const_ptr.*);

    try world.destroyEntity(e0);
    try testing.expect(world.getComponent(e0, .health) == null);
    try testing.expect(const_world.getComponent(e0, .health) == null);
    try testing.expectError(error.StaleEntity, world.addComponent(e0, .health, 75));
    try testing.expect(!world.stores.health.contains(e0.id));

    // Recycled slot e1 is unaffected by stale removeComponent(e0)
    const e1 = try world.createEntity();
    try testing.expectEqual(e0.id, e1.id);
    try world.addComponent(e1, .health, 80);

    world.removeComponent(e0, .health);
    try testing.expectEqual(@as(Health, 80), world.getComponent(e1, .health).?.*);

    world.removeComponent(e1, .health);
    try testing.expect(world.getComponent(e1, .health) == null);
}

test "World - Singleton with remove(u32) method is NOT invoked on destroyEntity" {
    const Wallet = struct {
        gold: u32 = 100,
        remove_calls: usize = 0,

        pub fn remove(self: *@This(), coins: u32) void {
            self.remove_calls += 1;
            self.gold -|= coins;
        }
    };

    const Stores = struct {
        health: SparseSet(Health),
        wallet: Singleton(Wallet),
    };
    const W = World(.{ .stores = Stores });
    var world = W.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try world.addComponent(e1, .health, 10);

    try world.destroyEntity(e0);
    try world.destroyEntity(e1);

    try testing.expect(!world.stores.health.contains(e1.id));
    try testing.expectEqual(@as(usize, 0), world.stores.wallet.get().remove_calls);
    try testing.expectEqual(@as(u32, 100), world.stores.wallet.get().gold);
}

test "World - atomic reserveEntity and commitReservations" {
    var world = TestWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    try world.destroyEntity(e0); // recycled = [0], gen[0] = 1 (odd = dead)

    const r_recycled = try world.reserveEntity();
    const r_fresh = try world.reserveEntity();

    try testing.expectEqual(e0.id, r_recycled.id);
    try testing.expectEqual(@as(GenerationType, 2), r_recycled.gen);
    try testing.expectEqual(@as(EntityIdType, 1), r_fresh.id);
    try testing.expectEqual(@as(GenerationType, 0), r_fresh.gen);

    // Both recycled and fresh reserved entities are NOT alive until commitReservations
    try testing.expect(!world.isAlive(r_recycled));
    try testing.expect(!world.isAlive(r_fresh));
    try testing.expect(world.ref(r_recycled.id) == null);
    try testing.expect(world.ref(r_fresh.id) == null);

    try world.commitReservations();
    try testing.expect(world.isAlive(r_recycled));
    try testing.expect(world.isAlive(r_fresh));
    try testing.expectEqual(r_recycled, world.ref(r_recycled.id).?);
    try testing.expectEqual(r_fresh, world.ref(r_fresh.id).?);

    try world.addComponent(r_fresh, .health, 99);
    try testing.expectEqual(@as(Health, 99), world.getComponent(r_fresh, .health).?.*);
}

test "group: empty Groups world has zero-sized GroupState and preserves dense order" {
    try testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(EmptyGroupWorld, "groups")));

    var world = EmptyGroupWorld.init(testing.allocator);
    defer world.deinit();

    const e1 = try world.createEntity();
    const e2 = try world.createEntity();
    const e3 = try world.createEntity();
    try world.addComponent(e1, .pos, .{ .x = 1, .y = 0 });
    try world.addComponent(e2, .pos, .{ .x = 2, .y = 0 });
    try world.addComponent(e3, .pos, .{ .x = 3, .y = 0 });

    try testing.expectEqual(e1.id, world.stores.pos.entities()[0]);
    try testing.expectEqual(e2.id, world.stores.pos.entities()[1]);
    try testing.expectEqual(e3.id, world.stores.pos.entities()[2]);

    world.removeComponent(e1, .pos);
    try testing.expectEqual(e3.id, world.stores.pos.entities()[0]);
    try testing.expectEqual(e2.id, world.stores.pos.entities()[1]);
}

test "group: insert A then B and B then A pack in O(1); value update preserves order" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();

    try world.addComponent(e0, .pos, .{ .x = 1, .y = 2 });
    try assertPrefixAligned(&world, 0);
    try world.addComponent(e0, .vel, .{ .dx = 3, .dy = 4 });
    try assertPrefixAligned(&world, 1);

    try world.addComponent(e1, .vel, .{ .dx = 5, .dy = 6 });
    try assertPrefixAligned(&world, 1);
    try world.addComponent(e1, .pos, .{ .x = 7, .y = 8 });
    try assertPrefixAligned(&world, 2);

    // Value-only update on existing member preserves size and order
    const first_before = world.stores.pos.entities()[0];
    const second_before = world.stores.pos.entities()[1];
    try world.addComponent(e0, .pos, .{ .x = 99, .y = 99 });
    try assertPrefixAligned(&world, 2);
    try testing.expectEqual(first_before, world.stores.pos.entities()[0]);
    try testing.expectEqual(second_before, world.stores.pos.entities()[1]);
    try testing.expectEqual(@as(f32, 99), world.getComponent(e0, .pos).?.x);
}

test "group: removeComponent, destroyEntity, and clearGroup unpack cleanly" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();
    for ([_]EntityRef{ e0, e1, e2 }, 0..) |e, i| {
        try world.addComponent(e, .pos, .{ .x = @floatFromInt(i), .y = 0 });
        try world.addComponent(e, .vel, .{ .dx = 1, .dy = 0 });
        try world.addComponent(e, .orphan, @intCast(i));
    }
    try assertPrefixAligned(&world, 3);

    world.removeComponent(e0, .pos);
    try assertPrefixAligned(&world, 2);
    try testing.expect(!world.stores.pos.contains(e0.id));
    try testing.expect(world.stores.vel.contains(e0.id));

    try world.destroyEntity(e1);
    try assertPrefixAligned(&world, 1);
    try testing.expectEqual(e2.id, world.groupView(.movers).groupSlice().entities[0]);

    world.clearGroup(.movers);
    try assertPrefixAligned(&world, 0);
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), world.stores.vel.count());
    try testing.expect(world.stores.orphan.contains(e2.id));
}

test "group: pack thrash keeps size and prefix aligned across reallocations" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    var entities: [32]EntityRef = undefined;
    for (0..32) |i| {
        entities[i] = try world.createEntity();
        try world.addComponent(entities[i], .pos, .{ .x = @floatFromInt(i), .y = 0 });
        try world.addComponent(entities[i], .vel, .{ .dx = 1, .dy = 0 });
    }
    try assertPrefixAligned(&world, 32);

    for (0..4) |_| {
        for (0..32) |i| {
            if (i % 2 == 0) world.removeComponent(entities[i], .vel);
        }
        try assertPrefixAligned(&world, 16);
        for (0..32) |i| {
            if (i % 2 == 0) try world.addComponent(entities[i], .vel, .{ .dx = 2, .dy = 0 });
        }
        try assertPrefixAligned(&world, 32);
    }
}

test "group: drift detection catches raw store mutation and syncGroups reconciles" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();

    // Intentional bulk raw inserts bypassing World.addComponent
    try world.stores.pos.insert(world.allocator, e0.id, .{ .x = 0, .y = 0 });
    try world.stores.pos.insert(world.allocator, e1.id, .{ .x = 1, .y = 0 });
    try world.stores.pos.insert(world.allocator, e2.id, .{ .x = 2, .y = 0 });
    try world.stores.vel.insert(world.allocator, e2.id, .{ .dx = 2, .dy = 0 });
    try world.stores.vel.insert(world.allocator, e0.id, .{ .dx = 0, .dy = 0 });

    if (builtin.mode.runtimeSafety()) {
        try testing.expect(world.hasGroupDrift(.movers));
    } else {
        try testing.expect(!world.hasGroupDrift(.movers));
    }

    world.syncGroups();
    try testing.expect(!world.hasGroupDrift(.movers));
    try assertPrefixAligned(&world, 2);

    const g = world.groupView(.movers).groupSlice();
    for (g.entities) |eid| {
        try testing.expect(eid == e0.id or eid == e2.id);
    }
}

test "World - clearEntities resets stores and groups, bumps live generations only, preserves singletons, and rejects ABA" {
    const MatchCfg = struct { round: u32 = 1 };
    const ResetStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        orphan: SparseSet(i32),
        cfg: Singleton(MatchCfg),
    };
    const ResetWorld = World(.{ .stores = ResetStores, .groups = MoverGroups });

    var world = ResetWorld.init(testing.allocator);
    defer world.deinit();

    // Empty world clearEntities is a clean no-op
    try world.clearEntities();
    try testing.expectEqual(@as(usize, 0), world.groupView(.movers).size());
    try testing.expect(!world.hasGroupDrift(.movers));

    world.stores.cfg.getMut().round = 7;

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    const e2 = try world.createEntity();
    for ([_]EntityRef{ e0, e1, e2 }, 0..) |e, i| {
        try world.addComponent(e, .pos, .{ .x = @floatFromInt(i), .y = 0 });
        try world.addComponent(e, .vel, .{ .dx = 1, .dy = 2 });
        try world.addComponent(e, .orphan, @intCast(i));
    }
    // Destroy e1 ahead of clearEntities so we test mixed live + already-dead slots
    try world.destroyEntity(e1);
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e1.id]);

    const pos_cap_before = world.stores.pos.capacity();
    try testing.expect(pos_cap_before >= 3);

    try world.clearEntities();

    // All entity stores cleared retaining capacity, groups reset with zero drift, singletons intact
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), world.stores.vel.count());
    try testing.expectEqual(@as(usize, 0), world.stores.orphan.count());
    try testing.expectEqual(pos_cap_before, world.stores.pos.capacity());
    try testing.expectEqual(@as(usize, 0), world.groupView(.movers).size());
    try testing.expect(!world.hasGroupDrift(.movers));
    try testing.expectEqual(@as(u32, 7), world.stores.cfg.get().round);

    // Every previously live entity bumped even -> odd; already-dead e1 NOT double-bumped
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e0.id]);
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e1.id]);
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e2.id]);
    try testing.expect(!world.isAlive(e0));
    try testing.expect(!world.isAlive(e1));
    try testing.expect(!world.isAlive(e2));
    try testing.expect(world.ref(e0.id) == null);
    try testing.expect(world.ref(e1.id) == null);
    try testing.expect(world.ref(e2.id) == null);

    // Calling clearEntities a second time is idempotent (no double-bump, no duplicate recycled IDs)
    try world.clearEntities();
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e0.id]);
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e1.id]);
    try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e2.id]);
    try testing.expectEqual(@as(usize, 3), world.recycled.items.len);

    // Newly created entities reuse recycled slots at bumped even generation 2; old refs stay invalid (no ABA)
    const n0 = try world.createEntity();
    const n1 = try world.createEntity();
    const n2 = try world.createEntity();
    const n3 = try world.createEntity();
    try testing.expectEqual(@as(EntityIdType, 0), n0.id);
    try testing.expectEqual(@as(GenerationType, 2), n0.gen);
    try testing.expectEqual(@as(EntityIdType, 1), n1.id);
    try testing.expectEqual(@as(GenerationType, 2), n1.gen);
    try testing.expectEqual(@as(EntityIdType, 2), n2.id);
    try testing.expectEqual(@as(GenerationType, 2), n2.gen);
    try testing.expectEqual(@as(EntityIdType, 3), n3.id);
    try testing.expectEqual(@as(GenerationType, 0), n3.gen);
    try testing.expect(!world.isAlive(e0));
    try testing.expect(world.isAlive(n0));

    // Subsequent grouped inserts pack cleanly with zero drift
    try world.addComponent(n0, .pos, .{ .x = 42, .y = 0 });
    try world.addComponent(n0, .vel, .{ .dx = 1, .dy = 0 });
    try testing.expectEqual(@as(usize, 1), world.groupView(.movers).size());
    try testing.expect(!world.hasGroupDrift(.movers));
}

test "World - clearEntities OOM leaves world state intact" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var world = GroupWorld.init(failing.allocator());
    defer world.deinit();

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try world.addComponent(e0, .pos, .{ .x = 1, .y = 2 });
    try world.addComponent(e0, .vel, .{ .dx = 3, .dy = 4 });
    try world.addComponent(e1, .pos, .{ .x = 5, .y = 6 });

    // Force the next allocation (recycled.ensureTotalCapacity) to fail
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, world.clearEntities());

    // World must be completely untouched
    try testing.expect(world.isAlive(e0));
    try testing.expect(world.isAlive(e1));
    try testing.expectEqual(@as(usize, 2), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 1), world.groupView(.movers).size());
    try testing.expect(!world.hasGroupDrift(.movers));
}

test "World - clearEventQueues clears only EventQueue singletons retaining capacity" {
    const EventQueue = @import("event/event_queue.zig").EventQueue;
    const HitEv = struct { damage: u32 };
    const ScoreEv = struct { delta: i32 };
    const CustomCache = struct {
        cleared: usize = 0,
        entries: u32 = 5,

        pub fn clearRetainingCapacity(self: *@This()) void {
            self.cleared += 1;
            self.entries = 0;
        }
    };

    const EvStores = struct {
        pos: SparseSet(Pos),
        hits: Singleton(EventQueue(HitEv)),
        scores: Singleton(EventQueue(ScoreEv)),
        cache: Singleton(CustomCache),
    };
    const EvWorld = World(.{ .stores = EvStores });

    var world = EvWorld.init(testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.addComponent(e, .pos, .{ .x = 1, .y = 2 });
    try world.stores.hits.getMut().push(world.allocator, .{ .damage = 10 });
    try world.stores.hits.getMut().push(world.allocator, .{ .damage = 20 });
    try world.stores.scores.getMut().push(world.allocator, .{ .delta = 1 });

    const hits_cap = world.stores.hits.get().capacity();
    const scores_cap = world.stores.scores.get().capacity();
    try testing.expect(hits_cap >= 2);
    try testing.expect(scores_cap >= 1);

    world.clearEventQueues();

    // EventQueues cleared retaining capacity
    try testing.expect(world.stores.hits.get().isEmpty());
    try testing.expect(world.stores.scores.get().isEmpty());
    try testing.expectEqual(hits_cap, world.stores.hits.get().capacity());
    try testing.expectEqual(scores_cap, world.stores.scores.get().capacity());

    // Non-event singletons (even those declaring clearRetainingCapacity) and entity stores untouched
    try testing.expectEqual(@as(usize, 0), world.stores.cache.get().cleared);
    try testing.expectEqual(@as(u32, 5), world.stores.cache.get().entries);
    try testing.expectEqual(@as(usize, 1), world.stores.pos.count());

    // Safe no-op on a World declaring zero EventQueue singletons
    var no_ev_world = TestWorld.init(testing.allocator);
    defer no_ev_world.deinit();
    const e0 = try no_ev_world.createEntity();
    try no_ev_world.addComponent(e0, .health, 42);
    no_ev_world.clearEventQueues();
    try testing.expectEqual(@as(Health, 42), no_ev_world.getComponent(e0, .health).?.*);
}

test "World - groupSize works on *World and *const World across mutations" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();
    const const_world: *const GroupWorld = &world;

    try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));
    try testing.expectEqual(@as(usize, 0), const_world.groupSize(.movers));

    const e0 = try world.createEntity();
    const e1 = try world.createEntity();
    try world.addComponent(e0, .pos, .{ .x = 1, .y = 2 });
    try testing.expectEqual(@as(usize, 0), const_world.groupSize(.movers));
    try world.addComponent(e0, .vel, .{ .dx = 3, .dy = 4 });
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    try testing.expectEqual(@as(usize, 1), const_world.groupSize(.movers));

    try world.addComponent(e1, .pos, .{ .x = 5, .y = 6 });
    try world.addComponent(e1, .vel, .{ .dx = 7, .dy = 8 });
    try testing.expectEqual(@as(usize, 2), const_world.groupSize(.movers));

    world.removeComponent(e0, .vel);
    try testing.expectEqual(@as(usize, 1), const_world.groupSize(.movers));

    try world.destroyEntity(e1);
    try testing.expectEqual(@as(usize, 0), const_world.groupSize(.movers));

    const e2 = try world.spawn(.{ .pos = .{ .x = 9, .y = 10 }, .vel = .{ .dx = 1, .dy = 1 } });
    try testing.expect(world.isAlive(e2));
    try testing.expectEqual(@as(usize, 1), const_world.groupSize(.movers));

    world.clearGroup(.movers);
    try testing.expectEqual(@as(usize, 0), const_world.groupSize(.movers));

    const e3 = try world.spawn(.{ .pos = .{ .x = 1, .y = 1 }, .vel = .{ .dx = 2, .dy = 2 } });
    try testing.expect(world.isAlive(e3));
    try testing.expectEqual(@as(usize, 1), const_world.groupSize(.movers));

    try world.clearEntities();
    try testing.expectEqual(@as(usize, 0), const_world.groupSize(.movers));
}

test "World - destroyAllInStore selectively destroys ungrouped and grouped stores with ABA safety" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    // Empty store is a clean no-op
    try world.destroyAllInStore(.orphan);
    try world.destroyAllInStore(.pos);
    try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));

    // e0: pos + vel + orphan (in movers AND orphan)
    // e1: pos + vel (in movers only)
    // e2: orphan only
    // e3: vel only
    const e0 = try world.spawn(.{ .pos = .{ .x = 0, .y = 0 }, .vel = .{ .dx = 1, .dy = 0 }, .orphan = @as(i32, 10) });
    const e1 = try world.spawn(.{ .pos = .{ .x = 1, .y = 0 }, .vel = .{ .dx = 2, .dy = 0 } });
    const e2 = try world.spawn(.{ .orphan = @as(i32, 20) });
    const e3 = try world.spawn(.{ .vel = .{ .dx = 3, .dy = 0 } });
    try testing.expectEqual(@as(usize, 2), world.groupSize(.movers));

    // Destroy all entities in ungrouped store `.orphan` -> destroys e0 and e2; e1 and e3 survive
    try world.destroyAllInStore(.orphan);
    try testing.expectEqual(@as(usize, 0), world.stores.orphan.count());
    try testing.expect(!world.isAlive(e0));
    try testing.expect(!world.isAlive(e2));
    try testing.expect(world.deref(e0) == null);
    try testing.expect(world.deref(e2) == null);
    try testing.expect(world.isAlive(e1));
    try testing.expect(world.isAlive(e3));
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
    try assertPrefixAligned(&world, 1);
    try testing.expectEqual(e1.id, world.groupView(.movers).groupSlice().entities[0]);

    // Destroy all entities in group-owned store `.pos` -> destroys e1; e3 survives untouched
    try world.destroyAllInStore(.pos);
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
    try testing.expect(!world.isAlive(e1));
    try testing.expect(world.deref(e1) == null);
    try testing.expect(world.isAlive(e3));
    try testing.expectEqual(@as(f32, 3), world.getComponent(e3, .vel).?.dx);

    // Recycling destroyed slots bumps even generation and resists ABA with stale refs
    const r0 = try world.createEntity();
    const r1 = try world.createEntity();
    const r2 = try world.createEntity();
    try testing.expectEqual(@as(GenerationType, 2), r0.gen);
    try testing.expectEqual(@as(GenerationType, 2), r1.gen);
    try testing.expectEqual(@as(GenerationType, 2), r2.gen);
    try testing.expect(!world.isAlive(e0));
    try testing.expect(!world.isAlive(e1));
    try testing.expect(!world.isAlive(e2));
}

test "World - destroyAllInStore OOM leaves world state completely untouched" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var world = GroupWorld.init(failing.allocator());
    defer world.deinit();

    const e0 = try world.spawn(.{ .pos = .{ .x = 1, .y = 2 }, .vel = .{ .dx = 3, .dy = 4 }, .orphan = @as(i32, 7) });
    const e1 = try world.spawn(.{ .pos = .{ .x = 5, .y = 6 }, .vel = .{ .dx = 7, .dy = 8 } });
    try testing.expectEqual(@as(usize, 0), world.recycled.capacity);

    // Force recycled.ensureUnusedCapacity to fail before any mutation
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, world.destroyAllInStore(.pos));

    try testing.expect(world.isAlive(e0));
    try testing.expect(world.isAlive(e1));
    try testing.expectEqual(@as(usize, 2), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 2), world.stores.vel.count());
    try testing.expectEqual(@as(usize, 1), world.stores.orphan.count());
    try testing.expectEqual(@as(usize, 2), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
}

test "World - spawn supports empty bundle, typed/runtime anonymous literals, ZST tags, and group packing" {
    const ActiveTag = struct {};
    const Stats = struct { hp: i32 = 100, armor: i32 = 5 };
    const SpawnStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        stats: SparseSet(Stats),
        active: SparseSet(ActiveTag),
    };
    const SpawnWorld = World(.{ .stores = SpawnStores, .groups = MoverGroups });

    var world = SpawnWorld.init(testing.allocator);
    defer world.deinit();

    const empty_e = try world.spawn(.{});
    try testing.expect(world.isAlive(empty_e));
    try testing.expectEqual(@as(usize, 0), world.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));

    var rx: f32 = 10.0;
    rx += 2.5;
    var ry: f32 = 20.0;
    ry += 1.5;

    const full_e = try world.spawn(.{
        .pos = .{ .x = rx, .y = ry },
        .vel = Vel{ .dx = -1.0, .dy = 2.0 },
        .stats = .{ .hp = 75 },
        .active = .{},
    });

    try testing.expect(world.isAlive(full_e));
    try testing.expectEqual(@as(f32, 12.5), world.getComponent(full_e, .pos).?.x);
    try testing.expectEqual(@as(f32, 21.5), world.getComponent(full_e, .pos).?.y);
    try testing.expectEqual(@as(f32, -1.0), world.getComponent(full_e, .vel).?.dx);
    try testing.expectEqual(@as(f32, 2.0), world.getComponent(full_e, .vel).?.dy);
    try testing.expectEqual(@as(i32, 75), world.getComponent(full_e, .stats).?.hp);
    try testing.expectEqual(@as(i32, 5), world.getComponent(full_e, .stats).?.armor);
    try testing.expect(world.getComponent(full_e, .active) != null);
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
    try testing.expectEqual(full_e.id, world.groupView(.movers).groupSlice().entities[0]);
}

test "World - spawn OOM rollback restores fresh and recycled entity slots, stores, and groups" {
    // Case 1: Fresh entity slot OOM across every allocation point (including after group pack)
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var world = GroupWorld.init(failing.allocator());
        defer world.deinit();

        const e0 = try world.spawn(.{ .pos = .{ .x = 1, .y = 2 }, .vel = .{ .dx = 3, .dy = 4 } });
        const next_before = world.next_entity;
        const gens_before = world.generations.items.len;

        var oom_count: usize = 0;
        var succeeded = false;
        var fail_after: usize = 0;
        while (fail_after < 64) : (fail_after += 1) {
            failing.fail_index = failing.alloc_index + fail_after;
            if (world.spawn(.{
                .pos = .{ .x = 10, .y = 20 },
                .vel = .{ .dx = 30, .dy = 40 },
                .orphan = @as(i32, 99),
            })) |spawned| {
                succeeded = true;
                try testing.expectEqual(next_before, spawned.id);
                try testing.expectEqual(@as(GenerationType, 0), spawned.gen);
                try testing.expectEqual(@as(usize, 2), world.groupSize(.movers));
                try testing.expect(!world.hasGroupDrift(.movers));
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                oom_count += 1;
                try testing.expectEqual(next_before, world.next_entity);
                try testing.expectEqual(gens_before, world.generations.items.len);
                try testing.expectEqual(@as(usize, 0), world.recycled.items.len);
                try testing.expectEqual(@as(usize, 1), world.stores.pos.count());
                try testing.expectEqual(@as(usize, 1), world.stores.vel.count());
                try testing.expectEqual(@as(usize, 0), world.stores.orphan.count());
                try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
                try testing.expect(!world.hasGroupDrift(.movers));
                try testing.expect(world.isAlive(e0));
            }
        }
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(oom_count > 0);
        try testing.expect(succeeded);
    }

    // Case 2: Recycled entity slot OOM rollback (after .pos & .vel packed into .movers)
    {
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var world = GroupWorld.init(failing.allocator());
        defer world.deinit();

        const e0 = try world.spawn(.{ .pos = .{ .x = 1, .y = 2 }, .vel = .{ .dx = 3, .dy = 4 } });
        const e1 = try world.createEntity();
        try world.destroyEntity(e1);
        try testing.expectEqual(@as(usize, 1), world.recycled.items.len);
        try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e1.id]);

        const next_before = world.next_entity;
        const gens_before = world.generations.items.len;

        var oom_count: usize = 0;
        var succeeded = false;
        var fail_after: usize = 0;
        while (fail_after < 64) : (fail_after += 1) {
            failing.fail_index = failing.alloc_index + fail_after;
            if (world.spawn(.{
                .pos = .{ .x = 10, .y = 20 },
                .vel = .{ .dx = 30, .dy = 40 },
                .orphan = @as(i32, 77),
            })) |spawned| {
                succeeded = true;
                try testing.expectEqual(e1.id, spawned.id);
                try testing.expectEqual(@as(GenerationType, 2), spawned.gen);
                try testing.expectEqual(@as(usize, 0), world.recycled.items.len);
                try testing.expectEqual(@as(usize, 2), world.groupSize(.movers));
                try testing.expect(!world.hasGroupDrift(.movers));
                break;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                oom_count += 1;
                try testing.expectEqual(next_before, world.next_entity);
                try testing.expectEqual(gens_before, world.generations.items.len);
                try testing.expectEqual(@as(usize, 1), world.recycled.items.len);
                try testing.expectEqual(e1.id, world.recycled.items[0]);
                try testing.expectEqual(@as(GenerationType, 1), world.generations.items[e1.id]);
                try testing.expect(!world.isAlive(e1));
                try testing.expect(!world.isAlive(.{ .id = e1.id, .gen = 2 }));
                try testing.expectEqual(@as(usize, 1), world.stores.pos.count());
                try testing.expectEqual(@as(usize, 1), world.stores.vel.count());
                try testing.expectEqual(@as(usize, 0), world.stores.orphan.count());
                try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
                try testing.expect(!world.hasGroupDrift(.movers));
                try testing.expect(world.isAlive(e0));
            }
        }
        failing.fail_index = std.math.maxInt(usize);
        try testing.expect(oom_count > 0);
        try testing.expect(succeeded);
    }
}

test "World - entityRegistry and loadEntityRegistry round-trip preserves EntityRef liveness, LIFO order, groups, and singletons" {
    const SaveStores = struct {
        pos: SparseSet(Pos),
        vel: SparseSet(Vel),
        score: Singleton(struct { points: u32 = 0 }),
    };
    const SaveGroups = struct {
        movers: FullOwning(.{ .pos, .vel }),
    };
    const SaveWorld = World(.{ .stores = SaveStores, .groups = SaveGroups });

    var src = SaveWorld.init(testing.allocator);
    defer src.deinit();

    const e0 = try src.spawn(.{ .pos = .{ .x = 1, .y = 2 }, .vel = .{ .dx = 3, .dy = 4 } });
    const e1 = try src.spawn(.{ .pos = .{ .x = 5, .y = 6 } });
    const e2 = try src.spawn(.{ .pos = .{ .x = 7, .y = 8 }, .vel = .{ .dx = 9, .dy = 10 } });
    const e3 = try src.createEntity();

    // Destroy in non-sorted order (e3, then e1) so recycled LIFO stack is [3, 1].
    try src.destroyEntity(e3);
    try src.destroyEntity(e1);
    // Recycle once (pops 1 -> gen 2) then destroy e0 (recycled becomes [3, 0]).
    const e1_reborn = try src.spawn(.{ .pos = .{ .x = 11, .y = 12 }, .vel = .{ .dx = 13, .dy = 14 } });
    try src.destroyEntity(e0);

    const const_src: *const SaveWorld = &src;
    const reg = const_src.entityRegistry();
    try testing.expectEqual(@as(EntityIdType, 4), reg.next_entity);
    try testing.expectEqual(@as(usize, 4), reg.generations.len);
    try testing.expectEqualSlices(EntityIdType, &.{ 3, 0 }, reg.recycled);

    // Load into a target World with existing entities and a pre-set singleton.
    var dst = SaveWorld.init(testing.allocator);
    defer dst.deinit();
    dst.stores.score.getMut().points = 999;
    _ = try dst.spawn(.{ .pos = .{ .x = -1, .y = -1 }, .vel = .{ .dx = -1, .dy = -1 } });

    try dst.loadEntityRegistry(reg.generations, reg.recycled);

    // Existing entity stores were cleared, groups reset with zero drift, singleton untouched.
    try testing.expectEqual(@as(usize, 0), dst.stores.pos.count());
    try testing.expectEqual(@as(usize, 0), dst.stores.vel.count());
    try testing.expectEqual(@as(usize, 0), dst.groupSize(.movers));
    try testing.expect(!dst.hasGroupDrift(.movers));
    try testing.expectEqual(@as(u32, 999), dst.stores.score.get().points);

    // Bulk load stores (simulating external deserializer) and reconcile groups.
    for (src.stores.pos.entities(), src.stores.pos.values()) |eid, val| {
        try dst.stores.pos.insert(dst.allocator, eid, val);
    }
    for (src.stores.vel.entities(), src.stores.vel.values()) |eid, val| {
        try dst.stores.vel.insert(dst.allocator, eid, val);
    }
    dst.syncGroups();

    try testing.expect(!dst.hasGroupDrift(.movers));
    try testing.expectEqual(@as(usize, 2), dst.groupSize(.movers));
    try testing.expect(dst.isAlive(e2));
    try testing.expect(dst.isAlive(e1_reborn));
    try testing.expect(!dst.isAlive(e0));
    try testing.expect(!dst.isAlive(e1));
    try testing.expect(!dst.isAlive(e3));
    try testing.expectEqual(@as(f32, 11), dst.getComponent(e1_reborn, .pos).?.x);

    // Next createEntity() calls must pop recycled stack in exact LIFO order: 0 (gen 2), then 3 (gen 2).
    const next_a = try dst.createEntity();
    const next_b = try dst.createEntity();
    try testing.expectEqual(EntityRef{ .id = 0, .gen = 2 }, next_a);
    try testing.expectEqual(EntityRef{ .id = 3, .gen = 2 }, next_b);
}

test "World - loadEntityRegistry with null recycled reconstructs deterministic reverse-order stack" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    // Slots: 0=dead(1), 1=live(0), 2=dead(3), 3=live(2), 4=dead(1)
    const gens = [_]GenerationType{ 1, 0, 3, 2, 1 };
    try world.loadEntityRegistry(&gens, null);

    const reg = world.entityRegistry();
    try testing.expectEqual(@as(EntityIdType, 5), reg.next_entity);
    try testing.expectEqualSlices(GenerationType, &gens, reg.generations);
    try testing.expectEqualSlices(EntityIdType, &.{ 4, 2, 0 }, reg.recycled);

    try testing.expect(!world.isAlive(.{ .id = 0, .gen = 0 }));
    try testing.expect(world.isAlive(.{ .id = 1, .gen = 0 }));
    try testing.expect(world.isAlive(.{ .id = 3, .gen = 2 }));

    // Lowest dead IDs are popped first: 0 (gen 2), 2 (gen 4), 4 (gen 2)
    try testing.expectEqual(EntityRef{ .id = 0, .gen = 2 }, try world.createEntity());
    try testing.expectEqual(EntityRef{ .id = 2, .gen = 4 }, try world.createEntity());
    try testing.expectEqual(EntityRef{ .id = 4, .gen = 2 }, try world.createEntity());
}

test "World - loadEntityRegistry rejects invalid registries without mutating World (stack and heap bitset paths)" {
    var world = GroupWorld.init(testing.allocator);
    defer world.deinit();

    const e0 = try world.spawn(.{ .pos = .{ .x = 4, .y = 5 }, .vel = .{ .dx = 1, .dy = 1 } });

    // 1. Out-of-bounds recycled ID
    try testing.expectError(
        error.InvalidEntityRegistry,
        world.loadEntityRegistry(&.{ 1, 0 }, &.{2}),
    );
    // 2. Even (live) generation ID listed in recycled
    try testing.expectError(
        error.InvalidEntityRegistry,
        world.loadEntityRegistry(&.{ 1, 0 }, &.{1}),
    );
    // 3. Duplicate ID in recycled (matching odd_count == 2)
    try testing.expectError(
        error.InvalidEntityRegistry,
        world.loadEntityRegistry(&.{ 1, 1, 0 }, &.{ 0, 0 }),
    );
    // 4. Missing odd-generation slot (recycled shorter than odd_count)
    try testing.expectError(
        error.InvalidEntityRegistry,
        world.loadEntityRegistry(&.{ 1, 1, 0 }, &.{0}),
    );
    // 5. Extra entry when no odd slots exist
    try testing.expectError(
        error.InvalidEntityRegistry,
        world.loadEntityRegistry(&.{ 0, 0 }, &.{0}),
    );

    // Original world must be completely untouched after all rejections.
    try testing.expectEqual(@as(EntityIdType, 1), world.entityRegistry().next_entity);
    try testing.expect(world.isAlive(e0));
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));

    // 6. Heap dynamic-bitset path (> 8192 entities): reject duplicate, then accept valid.
    const large_n = 9000;
    const large_gens = try testing.allocator.alloc(GenerationType, large_n);
    defer testing.allocator.free(large_gens);
    @memset(large_gens, 0);
    large_gens[100] = 1;
    large_gens[8999] = 3;

    try testing.expectError(
        error.InvalidEntityRegistry,
        world.loadEntityRegistry(large_gens, &.{ 8999, 8999 }),
    );
    try testing.expect(world.isAlive(e0));
    try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));

    try world.loadEntityRegistry(large_gens, &.{ 8999, 100 });
    try testing.expectEqual(@as(EntityIdType, large_n), world.entityRegistry().next_entity);
    try testing.expectEqualSlices(EntityIdType, &.{ 8999, 100 }, world.entityRegistry().recycled);
    try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));
    try testing.expect(!world.hasGroupDrift(.movers));
}

test "World - loadEntityRegistry maintains strong OOM atomicity" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var world = GroupWorld.init(failing.allocator());
    defer world.deinit();

    const e0 = try world.spawn(.{ .pos = .{ .x = 9, .y = 9 }, .vel = .{ .dx = 2, .dy = 3 } });

    const new_gens = [_]GenerationType{ 0, 1, 0, 1, 2, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1 };
    const new_recycled = [_]EntityIdType{ 15, 13, 11, 9, 7, 5, 3, 1 };

    var oom_count: usize = 0;
    var succeeded = false;
    var fail_after: usize = 0;
    while (fail_after < 16) : (fail_after += 1) {
        failing.fail_index = failing.alloc_index + fail_after;
        if (world.loadEntityRegistry(&new_gens, &new_recycled)) |_| {
            succeeded = true;
            try testing.expectEqual(@as(EntityIdType, new_gens.len), world.entityRegistry().next_entity);
            try testing.expectEqualSlices(EntityIdType, &new_recycled, world.entityRegistry().recycled);
            try testing.expectEqual(@as(usize, 0), world.groupSize(.movers));
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            oom_count += 1;
            try testing.expectEqual(@as(EntityIdType, 1), world.entityRegistry().next_entity);
            try testing.expect(world.isAlive(e0));
            try testing.expectEqual(@as(f32, 9), world.getComponent(e0, .pos).?.x);
            try testing.expectEqual(@as(usize, 1), world.groupSize(.movers));
            try testing.expect(!world.hasGroupDrift(.movers));
        }
    }
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(oom_count > 0);
    try testing.expect(succeeded);
}
