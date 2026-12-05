# Full-Owning Groups Specification

## Purpose

Defines EnTT-style full-owning groups (`FullOwning`, `FullOwningGroup`, internal `GroupRuntime`, `World.groupView`, `World.clearGroup`, and `GroupHook` integration) that keep entities owning all components of a declared group packed in aligned dense prefix slots `[0..size)` across every owned `SparseSet`.

**Authoritative sources**: `src/group/group.zig`, `src/store/sparse_set.zig`, `src/world.zig`, `examples/movers.zig`, `docs/05-groups.md`.

## Requirements

### Requirement: FullOwning Comptime Declaration Marker
`FullOwning(comptime field_tuple: anytype) type` SHALL declare a group's owned `Stores` field names as a comptime tuple of enum literals (e.g., `FullOwning(.{ .pos, .vel })`) and emit a marker struct exposing `pub const owned_fields: []const []const u8` and `pub const is_full_owning_group = true`.

#### Scenario: Invalid FullOwning tuples fail at comptime
- **GIVEN** a non-tuple argument, fewer than 2 field names, or duplicate field names within the same `FullOwning(...)` call
- **WHEN** `FullOwning` is evaluated at comptime
- **THEN** compilation MUST fail with a descriptive `@compileError`

---

### Requirement: Comptime Group Validation on World Construction
`WorldWithGroups` and `WorldWithGroupsAndRender` SHALL validate `Groups` against `Stores` at comptime via `validateGroups(Stores, Groups)` and reject any invalid configuration with `@compileError`:
1. `Groups` MUST be a struct (empty struct `Empty` is valid).
2. Every field of `Groups` MUST be a `FullOwning(...)` marker with at least 2 owned fields.
3. Every owned field name MUST exist as a field on `Stores`.
4. Every owned `Stores` field MUST be a `SparseSet(T)` (verified by presence of `Elem`, `group_hook`, `entity_ids`, `values`, and `swapDense`).
5. Every `Stores` field MUST belong to at most one group (exclusive ownership; double-own is forbidden).

#### Scenario: Exclusive ownership rejects overlapping groups at comptime
- **GIVEN** `Groups` declaring `movers: FullOwning(.{ .pos, .vel })` and `renderables: FullOwning(.{ .pos, .sprite })`
- **WHEN** `validateGroups` runs during `World` instantiation
- **THEN** compilation fails with an error citing `"double-own"` for field `pos`

#### Scenario: Non-SparseSet or unknown Stores field is rejected at comptime
- **GIVEN** a group referencing a nonexistent field `.nope` or a `DenseSparseSet` / `RingBufferedSparseSet` / `SingletonStore` field
- **WHEN** `validateGroups` runs during `World` instantiation
- **THEN** compilation fails with an error identifying the unknown field or requiring `SparseSet(T)`

---

### Requirement: Group Hook Wiring During World.init
During `World.init`, `GroupRuntime.wireHooks()` SHALL install a `GroupHook` on every `SparseSet` owned by any declared group, pointing `ctx` to `&self.groups` and binding comptime-generated `on_after_insert` and `on_before_remove` callbacks. Ungrouped stores MUST retain `group_hook == null` and keep unmodified insertion/swap-remove dense ordering.

#### Scenario: Empty Groups leaves all stores unhooked
- **GIVEN** `World(Stores, Systems)` (where `Groups == Empty`)
- **WHEN** `world.init(allocator)` completes
- **THEN** every `SparseSet` in `world.stores` has `group_hook == null`
- **AND** dense arrays preserve ordinary insert and swap-remove semantics

#### Scenario: Non-empty Groups hooks only owned stores
- **GIVEN** `Stores` with `pos`, `vel`, and `orphan` and `Groups` with `movers: FullOwning(.{ .pos, .vel })`
- **WHEN** `world.init(allocator)` completes
- **THEN** `pos.group_hook != null` and `vel.group_hook != null`
- **AND** `orphan.group_hook == null`

---

### Requirement: Immediate Packing on Structural Insert
When a new entity is structurally inserted into an owned `SparseSet`, `GroupRuntime.afterInsert` SHALL check whether the entity is not yet in `[0..size)` and now exists in *all* owned stores of that group. If so, it SHALL swap the entity into dense index `size` on every owned store via `swapDense` and increment `size` by `1`.

#### Scenario: Complete membership packs regardless of insert order
- **GIVEN** a `WorldWithGroups` with `movers: FullOwning(.{ .pos, .vel })`
- **WHEN** entity `e` receives `pos` then `vel` (or `vel` then `pos`)
- **THEN** after the first insert `view.size() == 0`
- **AND** after the second insert `view.size() == 1` and `e.id` occupies dense index `0` in both `pos` and `vel`

#### Scenario: Incomplete entities stay outside the packed prefix
- **GIVEN** two complete members `e0`, `e1` and a third entity `e2` having only `pos`
- **WHEN** `groupSlice()` is inspected
- **THEN** `view.size() == 2`, `pos.getCount() == 3`, `vel.getCount() == 2`, and `e2.id` does NOT appear in `groupSlice().entities`

#### Scenario: Value-only insert does not alter group size or ordering
- **GIVEN** two packed group members `e0` and `e1`
- **WHEN** `pos.insert(e0.id, new_val)` updates an already-present component
- **THEN** `on_after_insert` is not invoked, `view.size()` remains `2`, dense slot ordering is unchanged, and the stored value is updated

#### Scenario: OOM during completing insert never partially packs the group
- **GIVEN** entity `e` with `pos` inserted and a `vel` store whose allocator fails on the next allocation
- **WHEN** `vel.insert(e.id, v)` returns `error.OutOfMemory`
- **THEN** `on_after_insert` is not called, `view.size()` remains `0`, `pos.has(e.id)` remains `true`, and `vel.has(e.id)` remains `false`

---

### Requirement: Immediate Unpacking Before Component Removal or Entity Destruction
When an owned `SparseSet` removes an entity via `remove(id)` (directly or via `World.destroyEntity`), `GroupRuntime.beforeRemove` SHALL execute before the store removes the entity. If `size > 0` and the entity currently occupies an index `< size`, it SHALL swap the entity with dense index `size - 1` across every owned store via `swapDense` and decrement `size` by `1`.

#### Scenario: Removing one owned component unpacks the entity while keeping sibling components
- **GIVEN** three packed members `e0`, `e1`, `e2` (`size == 3`)
- **WHEN** `world.stores.pos.remove(e0.id)` is called
- **THEN** `view.size()` becomes `2`
- **AND** `pos.has(e0.id)` is `false` while `vel.has(e0.id)` remains `true` outside `[0..2)`
- **AND** remaining members `e1` and `e2` occupy `[0..2)` in identical entity-ID order across `pos` and `vel`

#### Scenario: Destroying a group member leaves no ghost IDs in the prefix
- **GIVEN** two packed members `e0` and `e1` (`size == 2`)
- **WHEN** `try world.destroyEntity(e0)` is called
- **THEN** `view.size()` becomes `1`, `e0.id` is removed from both `pos` and `vel`, and `groupSlice().entities[0] == e1.id`

#### Scenario: Debug safety builds verify cross-store prefix alignment
- **GIVEN** a build with `std.debug.runtime_safety == true`
- **WHEN** an entity is packed in `afterInsert` or unpacked in `beforeRemove`
- **THEN** `GroupRuntime` asserts that the entity occupies the same dense index `< size` on all owned stores and that `entity_ids[0..size)` are identical across all owned stores

---

### Requirement: FullOwningGroup View and groupSlice Semantics
`FullOwningGroup(Stores, Groups, .name)` and `world.groupView(.name)` SHALL provide a non-owning view `{ stores: *Stores, size_ptr: *const usize }` addressed by the `Groups` field name.
- `FullOwningGroup` MUST fail at comptime if `.name` is not a field on `Groups`, is not `FullOwning(...)`, or if any owned `Stores` field is named `"entities"` (which collides with `groupSlice().entities`).
- `view.size()` SHALL return `self.size_ptr.*`.
- `view.groupSlice()` SHALL read `size()` once and return a generated struct containing `entities: []EntityIdType` (from `owned[0].entity_ids.items[0..n]`) and one mutable `[]Elem` field per owned store name (`store.values.items[0..n]`), all guaranteed to have identical length `n`.
- Systems MUST re-derive `groupSlice()` on every `update` / `render` and MUST NOT cache returned slices across structural mutations or reallocations.

#### Scenario: groupSlice re-derives valid aligned slices after dense capacity reallocations
- **GIVEN** a `FullOwningGroup` bound during `World.init`
- **WHEN** 64 complete members are inserted (forcing multiple backing-array reallocations)
- **THEN** `view.groupSlice()` returns `entities`, `pos`, and `vel` slices each of length `64` with aligned indices
- **AND** mutating `g.pos[i]` mutates the underlying store value directly

#### Scenario: Owned field named "entities" is rejected at comptime
- **GIVEN** a group owning a `Stores` field named `entities`
- **WHEN** `FullOwningGroup(Stores, Groups, .group_name)` is evaluated
- **THEN** compilation fails with `@compileError` citing collision with `groupSlice().entities`

---

### Requirement: Safe Bulk Group Clearing
`World.clearGroup(self: *Self, comptime group_name: anytype) void` SHALL look up `group_name` on `Groups` at comptime (emitting `@compileError` for unknown group names), call `clearUnchecked()` on every owned store of that group, and reset the group's runtime size to `0` without affecting ungrouped stores.

#### Scenario: clearGroup clears owned stores and preserves ungrouped stores
- **GIVEN** a complete member `e` in `movers` (`pos`, `vel`) that also has a component in ungrouped store `orphan`
- **WHEN** `world.clearGroup(.movers)` is called
- **THEN** `world.groupView(.movers).size() == 0`
- **AND** `pos.getCount() == 0` and `vel.getCount() == 0`
- **AND** `orphan.has(e.id)` remains `true`

## Traceability & Notes

- **Exports**: `FullOwning`, `FullOwningGroup` (`src/root.zig:21-22`), `GroupHook` (`src/root.zig:19`).
- **World APIs**: `groupView`, `clearGroup` (`src/world.zig:173-196`).
- **Internal**: `GroupRuntime`, `validateGroups`, `validateGroupsMessage`, `findGroupIndexByName` (`src/group/group.zig`; unexported from `ecs` since `0.1.3`).
- **Unit tests**: `src/group/group.zig:416-519`, `src/world.zig:793-1145`, `src/world.zig:1270-1298` (render system binding a group view), `examples/movers.zig`.
