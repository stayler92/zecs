# Proposal

## Why

Consumers building full-world multiplayer prediction/rollback (such as `zecs-net 0.2.0`), undo/redo stacks, or disk/wire save-load currently cannot snapshot or restore a `World`'s entity registry (`next_entity`, `generations`, `recycled`), `SparseSet(T)` stores, and `FullOwning` group state without reaching into private `World` fields. Because `Singleton(T)` fields commonly hold non-POD resources (`ClientNet`, `EventQueue`, external handles) and `SparseSet(T)` dense ordering governs deterministic iteration, `zecs` needs a safe-by-default, zero-alloc-steady-state snapshot/restore API plus a sanctioned entity registry load boundary.

## What Changes

- Add capacity-retaining `SparseSet(T).copyFrom(allocator, src)` preserving exact dense ordering (`entity_ids` and `values`), supporting zero-sized components, maintaining strong OOM atomicity, and bumping debug `structural_version`.
- Add `World.Snapshot(options)` (unmanaged, value-typed, zero-allocation `.empty` initial state) with dense-only store capture (`capture(allocator, *const World)`) and atomic deterministic restore (`restore(*World)`):
  - Includes the entity registry (`next_entity`, `generations`, exact `recycled` LIFO stack), all `.entity_store` fields by default, and `FullOwning` group prefix sizes.
  - Excludes all `.singleton` fields by default; callers opt in POD singletons via `.singletons = .{ ... }` with comptime rejection of `deinit`-declaring resource types.
  - Supports optional `.exclude_stores = .{ ... }` for derived/cache `.entity_store` fields, rejecting partial `FullOwning` group splits at compile time and clearing excluded stores on `restore` so ghost IDs and ABA bugs cannot occur.
  - Stores only flat dense arrays (`entity_ids` + `values`) per captured store (zero sparse pages allocated in snapshot rings) so steady-state `capture` is pure contiguous `@memcpy` with zero heap allocations.
- Add a sanctioned Save/Load entity registry boundary on `World`:
  - Read-only inspection method: `world.entityRegistry()` returning a value-typed `EntityRegistryView` (`next_entity`, `generations: []const GenerationType`, `recycled: []const EntityIdType`).
  - Validated bulk loader: `try world.loadEntityRegistry(generations, recycled)` (with `recycled: ?[]const EntityIdType` — validating exact invariants when supplied, or deterministically rebuilding `recycled` from odd generations when `null`), clearing entity stores and resetting `FullOwning` groups atomically before installing the registry so external serializers can follow with bulk store loads and `world.syncGroups()`.
- Export `EntityRegistryView` from `src/root.zig` and add snapshot/registry logging coverage under `.world` / `.store` categories without breaking any existing public `ecs` APIs.

## Capabilities

### New Capabilities
- `world-snapshots`: Dense-only `World.Snapshot(options)` capture and atomic deterministic rollback/restore, comptime singleton POD and group-boundary validation, excluded-store clear-on-restore, and `World` Save/Load entity registry inspection and validated loading.

### Modified Capabilities
- `component-storage`: Add `SparseSet(T).copyFrom(allocator, src)` with capacity retention, exact dense order preservation, ZST support, strong OOM atomicity, pointer/slice invalidation, and runtime-safe `structural_version` tracking.

## Impact

- **Source files**: `src/store/sparse_set.zig`, `src/world.zig`, `src/group/group.zig`, `src/root.zig`, new `src/snapshot.zig`.
- **Public API**: Strictly additive (`SparseSet.copyFrom`, `World.Snapshot`, `World.entityRegistry`, `EntityRegistryView`, `World.loadEntityRegistry`). Zero breaking changes to existing `World`, `SparseSet`, `Singleton`, `Commands`, or `Schedule` APIs.
- **Dependencies**: None (pure Zig `std`, zero I/O or serialization format lock-in).
- **Backlog**: Resolves `BL-06` in `BACKLOG.md`.
