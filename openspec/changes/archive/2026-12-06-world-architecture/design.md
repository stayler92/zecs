# Design

## Context

See `proposal.md` for motivation. Today `src/world.zig` defines four combinatorial wrappers (`World`, `WorldWithGroups`, `WorldWithRender`, `WorldWithGroupsAndRender`), pins `World` in memory via `init(self, allocator)` because of internal self-pointers (`GroupHook.ctx -> world.groups -> &world.stores` and systems pointing into `world.stores`), and duck-types `clearTickScoped()` / `advanceRingBuffers()`. Meanwhile `src/store/sparse_set.zig` carries a 32-byte `?GroupHook` and a `clearRetainingCapacityUnchecked()` escape hatch solely for eager hooked group packing.

This change establishes the pure-data `World` and generic event/timing foundation so the follow-up `schedule-execution` change can build compiler-enforced views, comptime conflict analysis, and encapsulated single/multi-threaded runners without modifying `World` internals.

## Goals / Non-Goals

**Goals:**
- Unify `World` under a single pure-data `World(Config)` type with value-return `init(allocator)` and zero self-referential pointers.
- Enforce uniform `Stores` (`SparseSet(T)` and `Singleton(T)` only) via `store_kind`.
- Eliminate `?GroupHook` from `SparseSet(T)` while preserving O(1) incremental `FullOwning` group packing via comptime-dispatched `World` methods, plus safe-build drift detection and `syncGroups()`.
- Provide lock-free atomic entity reservation and subset-typed `Commands(SubsetStores)` ready for concurrent workers in `schedule-execution`.
- Provide generic `EventQueue(T)`, `FixedClock`, and `MergeStructs` with zero OS/platform dependencies.

**Non-Goals:**
- System definitions, parameter-injected views (`Read`/`Write`/`Query`/`Group`/`EventReader`/`EventWriter`), `Schedule`, `ConflictGraph`, or multi-threaded executors (all scoped to Change 2: `schedule-execution`).
- Built-in scene-graph hierarchies or Flecs-style ECS relations (entity-to-entity links use plain `EntityRef` components per agreed B1 design).
- Concrete platform/device schemas (keyboard/mouse/gamepad enums, GPU frame surfaces, audio mixers, network transports).

## Decisions

### D1: Single `World(Config)` pure-data type owning one `allocator`
- **Choice**: `pub const WorldConfig = struct { stores: type, groups: type = Empty };` and `pub fn World(comptime config: WorldConfig) type`. `World` holds one `allocator: std.mem.Allocator` field, initialized via `pub fn init(allocator: std.mem.Allocator) Self` returning by value.
- **Rationale**: Eliminates the $2^N$ `WorldWith*` explosion. Because `World` is instantiated once (not 50× like `SparseSet`), storing one 16-byte allocator keeps `createEntity()`, `addComponent()`, `destroyEntity()`, `flushCommands()`, and `deinit()` ergonomic while keeping `SparseSet(T)` and `EventQueue(T)` unmanaged.
- **Alternatives considered**:
  - Unmanaged `World` (passing `allocator` to every `createEntity`/`addComponent`/`flushCommands`): extra boilerplate on every call for negligible memory savings (16 bytes once per world).
  - Keeping `Systems`/`RenderSystems` inside `World`: rejected — couples targets (headless server vs. desktop vs. WASM) and forces self-referential pinning.

### D2: Hook-free comptime `FullOwning` groups with safe-build drift detection
- **Choice**: Remove `GroupHook`, `group_hook: ?GroupHook`, and `clearRetainingCapacityUnchecked()` from `SparseSet(T)`. `World` stores `group_sizes: [num_groups]usize = @splat(0)` (zero-sized when `num_groups == 0`) and, in runtime-safe builds (`builtin.mode.runtimeSafety()`), `group_store_versions: [num_owned_stores]usize` recording each owned store's `structuralVersion()` after every `World`-mediated mutation or `syncGroups()` call.
- **How packing works**:
  - `World.addComponent(ref, comptime field, value)` inserts into `@field(self.stores, @tagName(field))` and, at comptime, if `field` belongs to group `gi`, immediately runs the O(1) swap-into-prefix check across the group's owned stores (using `&self.stores`, never storing a pointer on `self`).
  - `World.removeComponent(ref, comptime field)` and `World.clearEntityComponents(id)` unpack in O(1) before removing if `field` is group-owned.
  - `World.clearGroup(comptime group_name)` clears all owned stores via `clearRetainingCapacity()` and zeroes `group_sizes[gi]`.
  - `World.syncGroups()` performs a linear-time partition pass over each group's smallest owned store to reconcile groups after bulk raw inserts, updating `group_sizes` and `group_store_versions`.
  - `World.groupView(comptime group)` returns a lightweight temporary `FullOwningGroup` holding `&self.stores` and `&self.group_sizes[gi]` (asserting `group_store_versions` match in runtime-safe builds so accidental unmediated `world.stores.pos.insert(...)` fails loudly).
- **Rationale**: Shrinks `SparseSet(T)` by 32 bytes, eliminates runtime function-pointer indirection, removes all self-referential pointers from `World` (unpinning `World`), and removes hidden cross-store writes during parallel system execution.
- **Alternatives considered**:
  - Keeping `GroupHook` on `SparseSet`: hides cross-store mutations from parallel schedulers and forces pinned `World`.
  - Pure O(N) re-sort every tick: wastes O(N) work when 0 or 1 entity changes.

### D3: Field-tag addressing on `World` component methods
- **Choice**: `world.addComponent(ref, .pos, val)`, `world.removeComponent(ref, .pos)`, `world.getComponent(ref, .pos)` accept a comptime enum literal `.field_name` (validated at comptime to be an `.entity_store` field on `Stores`).
- **Rationale**: Gives `World` comptime knowledge of *which* store field is mutated so D2's group pack/unpack compiles inline with zero runtime lookup, while preserving anonymous struct literal inference (`val: @FieldType(Stores, @tagName(field)).Elem`). `entity/constants.zig`'s standalone `getComponent(&generations, ref, &store)` remains available for raw store pointers.
- **Alternatives considered**: Passing `&world.stores.pos` (cannot distinguish two stores of the same `Elem` type or resolve group index at comptime without hooks).

### D4: Lock-free atomic entity ID reservation (S2)
- **Choice**: `World` exposes `EntityReservation` state used by `Commands.spawn()`:
  - `recycled` IDs live in `std.ArrayList(EntityIdType)`. Before a parallel reservation window (`beginReservations()`), `World` snapshots `recycled_cursor: std.atomic.Value(usize)` initialized to `recycled.items.len` and `next_entity_atomic: std.atomic.Value(EntityIdType)` initialized to `next_entity` (note: in single-threaded / outside-window calls, `reserveEntity()` works directly via the same atomics kept in sync with `next_entity` and `recycled.items.len`!).
  - `reserveEntity()` attempts a CAS loop to decrement `recycled_cursor`: if `> 0`, it claims `id = recycled.items[new_cursor]` and reads `gen = generations.items[id]` (immutable during reservation window!). Otherwise it atomically increments `next_entity_atomic` (checking `< maxInt(EntityIdType)`, returning `error.TooManyEntities`) and returns `.{ .id = id, .gen = 0 }`.
  - `commitReservations()` runs single-threaded at the sync point: shrinks `recycled.items.len` to `recycled_cursor`, extends `generations` with `0` up to `next_entity_atomic`, and updates `next_entity = next_entity_atomic`.
- **Rationale**: Zero locks during parallel waves, immediate real `EntityRef` usable for cross-entity links (`ChildOf { parent = new_ref }`) in the same wave, and full reuse of recycled entity IDs without leaking ID space.
- **Alternatives considered**:
  - S1 placeholder handles: stricter bit-identical ST == MT entity IDs, but prevents storing a real `EntityRef` in existing components during the same wave; user explicitly chose S2 flexibility.

### D5: Subset-typed `Commands(SubsetStores)` with flat `ops` + aligned `payload` arena
- **Choice**: `Commands(comptime SubsetStores: type)` validates at comptime that every field of `SubsetStores` is an `.entity_store` (or `SubsetStores == Empty`). Internally it stores:
  - `ops: std.ArrayList(Op)` where `Op` is compact (`kind: enum(u8) { spawn, destroy, add, remove }`, `field_idx: u16`, `entity: EntityRef`, `payload_offset: u32`)
  - `payload: std.ArrayList(u8)` (aligned bump bytes for `add` values; zero bytes pushed for ZST components!)
  - `reserver: ?*EntityReserver` (or passed into `spawn(world)` / bound before a stage runs by `Schedule`)
  - `world.flushCommands(&cmds)` validates at comptime that every field of `SubsetStores` exists in `World.StoresType` with identical `Elem`, calls `self.commitReservations()`, and switches on `op.kind` / comptime `field_idx` to apply `destroyEntity`, `addComponent`, or `removeComponent` in exact emission order (ignoring stale targets cleanly without erroring), then calls `cmds.clearRetainingCapacity()`.
- **Rationale**: Constant ~64-byte struct size even with 100+ stores; zero per-tick allocations once warm; one `Commands(SimStores)` works unchanged across `ServerWorld`, `ClientWorld`, and `TestWorld`; zero `anyopaque` at the public API boundary.
- **Alternatives considered**:
  - Tagged union over all component types: bloats every `Op` to the largest component's size.
  - Per-field `ArrayList(T)` inside `Commands`: scales struct size with `24 * num_fields` per system buffer.

### D6: Generic `EventQueue(T)` and `FixedClock`
- **Choice**:
  - `EventQueue(T)` wraps an unmanaged `std.ArrayList(T) = .empty` with `store_kind` NOT set (so it lives inside `Singleton(EventQueue(T))` cleanly via `.empty` + `deinit(allocator)`), exposing `push(allocator, value)`, `appendSlice(allocator, slice)`, `items() []const T`, `len()`, `isEmpty()`, `clearRetainingCapacity()`, and `clearAndFree(allocator)`.
  - `FixedClock` is a pure value struct (`step_dt: f32`, `max_steps: u32 = 5`, `accumulator: f32 = 0`, `last_dropped: f32 = 0`) with `init(step_dt, max_steps)`, `accumulate(dt: f32)`, `step() bool`, and `alpha() f32`.
- **Rationale**: Replaces ad-hoc `CommandQueues` and hardcoded desktop `InputState` with zero-assumption generic building blocks that support multi-reader safety and fixed-step edge preservation across all platforms.

### D7: `MergeStructs` using Zig 0.17 SoA `@typeInfo` and `@Struct`
- **Choice**: `MergeStructs(comptime struct_types: anytype) type` iterates `@typeInfo(S).@"struct"` (`field_names`, `field_types`, `field_attrs` — Zig 0.17 SoA layout), checks for duplicate field names at comptime (emitting `@compileError`), and constructs the merged struct via `@Struct(.auto, null, &names, &types, &attrs)`.
- **Rationale**: Idiomatic, transparent Zig composition with zero plugin-registry magic and full preservation of default values and alignments.

## Risks / Trade-offs

- **[Risk] Bypassing `World` with raw `world.stores.pos.insert(...)` on a grouped store** → **Mitigation**: Runtime-safe builds assert `group_store_versions` on `groupView()` so accidental bypasses panic immediately with a clear message; intentional bulk raw loads call `world.syncGroups()`.
- **[Risk] `SparseSet` `GroupHook` removal supersedes unarchived `component-storage` requirement** → **Mitigation**: Explicitly documented in `proposal.md`; when archiving both changes, `world-architecture` removes `GroupHook` cleanly and leaves `SparseSet` simpler and smaller.
- **[Risk] `Commands.spawn()` needs access to `World`'s atomic reserver** → **Mitigation**: Provide a tiny type-erased or concrete `*EntityReserver` handle (obtained via `world.reserver()`) that `Commands` can bind (`cmds.bindReserver(world.reserver())`) or accept per call (`cmds.spawn(world.reserver())`), keeping `Commands` decoupled from `World`'s full type while remaining 100% lock-free!
- **[Risk] `examples/` temporarily run functions directly between Change 1 and Change 2** → **Mitigation**: Keep `examples/movers.zig` and `examples/render_observer.zig` compiling, running, and asserting expected output in Change 1 using pure-data `World`, then upgrade them to `Schedule` in Change 2.
- **[Risk] Breaking removal of `InputState` and `CommandQueues`** → **Mitigation**: No external consumers depend on `zecs` yet; `render_observer.zig` and unit tests demonstrate user-defined input/event structs inside `Singleton(EventQueue(T))`.
