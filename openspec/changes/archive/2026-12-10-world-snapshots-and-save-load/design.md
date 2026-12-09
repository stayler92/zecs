# Design

## Context

See [proposal.md](proposal.md) for motivation (`BL-06` / `zecs-net 0.2.0` full-world rollback, undo/redo, and Save/Load).

Today in `zecs`:
- `World(Config)` ([src/world.zig](../../../src/world.zig)) owns `stores`, value-typed `groups: GroupState(Stores, Groups)`, `next_entity: EntityIdType`, `recycled: ArrayList(EntityIdType)`, `generations: ArrayList(GenerationType)`, and lock-free `reserver_state` guarded by `reservations_active: bool`.
- `SparseSet(T)` ([src/store/sparse_set.zig](../../../src/store/sparse_set.zig)) is unmanaged (`.empty` / `deinit(allocator)`), stores paged sparse lookup tables (`PAGE_SIZE = 1024`, 4 KB per page), dense `entity_ids` + `values_storage` (`void` for ZSTs), and runtime-safe-only `structural_version`.
- `FullOwning` groups ([src/group/group.zig](../../../src/group/group.zig)) pack common entities into aligned dense prefix `[0..sizes[gi])` and track per-owned-store `structural_version` in runtime-safe builds to detect unmediated raw mutations.
- `Singleton(T)` ([src/store/singleton.zig](../../../src/store/singleton.zig)) holds arbitrary value types OR resource-owning types (`EventQueue`, `ArrayList`, `ClientNet`) that auto-invoke `deinit()` / `deinit(allocator)` on `World.deinit()`.

Every fallible mutation in `zecs` (`SparseSet.insert`, `World.spawn`, `World.clearEntities`, `World.destroyAllInStore`, `EntityReserver.commit`) follows a strict **reserve-then-commit** pattern for strong OOM atomicity, and all runtime-safety checks compile away to zero bytes/instructions in `ReleaseFast`.

## Goals / Non-Goals

**Goals:**
- Make the hot path (`Snapshot.capture` every tick in a 32–64 slot rollback ring) zero-allocation once warmed and pure contiguous `@memcpy` (zero sparse-table writes, zero sparse-page RAM in snapshots).
- Guarantee bit-for-bit deterministic rollback: exact `next_entity`, `generations`, `recycled` LIFO order, dense `SparseSet` order, and `FullOwning` group prefix sizes (no `syncGroups()` re-partitioning).
- Make the API safe by default: include all `.entity_store`s unless opted out, exclude all `.singleton`s unless opted in, reject non-POD singletons and split `FullOwning` groups at compile time, and eliminate ghost/ABA entity IDs on restore.
- Preserve strong OOM atomicity across `SparseSet.copyFrom`, `Snapshot.capture`, `Snapshot.restore`, and `World.loadEntityRegistry`.
- Provide a minimal, validated Save/Load entity registry boundary (`entityRegistry()`, `EntityRegistryView`, `loadEntityRegistry`) without adding any serialization format or I/O into `zecs`.

**Non-Goals:**
- Binary, JSON, or wire serialization codecs, endianness handling, or schema migration (belongs in userland / `zecs-net`).
- Delta compression or per-component dirty tracking (explicitly YAGNI-gated under `BL-13`; dense `@memcpy` avoids adding overhead to `Write(T).valuesMut()`).
- Custom `clone`/`copyFrom` hooks for non-POD singletons (can be added additively later if a concrete consumer ever needs it).
- Cross-`World` schema-subset snapshots (like `Commands(SubsetStores)`): partial entity-store rollback across mismatched `World` schemas creates ghost-ID/missing-component hazards; separate `World` instances (`SimWorld` + `FxWorld`) remain the recommended boundary when FX should survive rollbacks.

## Decisions

### 1. Dense-Only Snapshot Storage (`DenseStoreSnapshot(T)`)
**Decision:** Inside `World.Snapshot(options)`, each included `.entity_store` (`SparseSet(T)`) is stored as a lightweight dense-only buffer:
```zig
fn DenseStoreSnapshot(comptime T: type) type {
    const is_zst = @sizeOf(T) == 0;
    return struct {
        entity_ids: std.ArrayList(EntityIdType) = .empty,
        values_storage: if (is_zst) void else std.ArrayList(T) = if (is_zst) {} else .empty,
    };
}
```
- `capture(allocator, *const World)` copies only `entity_ids` and `values` via `@memcpy` (zero sparse page allocations, zero sparse index clearing/rebuilding).
- `restore(*World)` writes dense slices back into each `world.stores.<field>` via an internal `SparseSet` reserve-and-commit helper that clears old sparse slots in O(`dst.count`), `@memcpy`s dense arrays, and scatters new sparse indices in O(`src.count`).

**Alternatives considered:**
- *Storing full `SparseSet(T)` inside each `Snapshot`:* Wastes 4 KB per active page per store per ring slot (e.g., 64 slots * 12 stores * 4 KB >= 3 MB of unused sparse pages) and wastes sparse clear+rebuild cycles on every single tick even though snapshots are never queried by entity ID.
- *Single flat byte blob per snapshot:* Avoids per-store `ArrayList` headers, but breaks per-store warm capacity retention (a small growth in one store reallocates the whole blob) and adds alignment bookkeeping for `align(16)` components.

### 2. Asymmetric Store Defaults (`.entity_store` Opt-Out, `.singleton` Opt-In)
**Decision:** `World.Snapshot(options)` accepts an anonymous comptime struct with optional fields:
- `.singletons = .{ ... }` (default `.{}`): explicit opt-in list of POD `.singleton` field tags.
- `.exclude_stores = .{ ... }` (default `.{}`): optional opt-out list of `.entity_store` field tags (e.g., derived caches).

On `restore`:
- All included `.entity_store`s are restored verbatim in exact dense order.
- All `.exclude_stores` `.entity_store`s are cleared via `clearRetainingCapacity()`, and any `FullOwning` group whose stores are all excluded has its size reset to `0` with synchronized structural versions.
- All non-opted-in `.singleton` stores are untouched.

Comptime validation enforces:
- Every option field name is `"singletons"` or `"exclude_stores"`.
- No duplicate field tags, unknown field tags, or wrong `store_kind`.
- No `FullOwning` group may be split between included and excluded stores (either 0 or all `owned_fields` of a group are in `.exclude_stores`).
- Every opted-in singleton passes recursive `hasDeinit(T) == false` across by-value containers (`struct`, `union`, `optional`, `array`), rejecting `EventQueue`, `ArrayList`, `HashMap`, `ClientNet`, `Singleton(?Owned)`, and structs embedding them, while permitting pure value structs (e.g. `GameState`, `FixedClock`, `std.Random.DefaultPrng`, slices/pointers to static data).

**Alternatives considered:**
- *Opt-in list for `.entity_store`s:* Easy to forget a newly added gameplay component store, causing silent rollback desyncs, and leaves un-snapshotted stores dangling with out-of-bounds/ABA ghost IDs unless cleared anyway.
- *Leaving excluded `.entity_store`s untouched on restore:* Unsafe because `SparseSet` dense iteration does not check `generations`, so entities created in a discarded timeline remain as out-of-bounds ghost IDs or alias recycled slots.
- *Rejecting any pointer/slice inside opted-in singletons:* Too restrictive — blocks benign immutable references like `level_name: []const u8` or static config pointers. Checking `deinit` catches actual resource-owning Zig types cleanly.

### 3. Two-Phase Strong OOM Atomicity on `SparseSet` and `Snapshot`
**Decision:** Split `SparseSet(T)`'s bulk dense replacement into two helpers:
1. `reserveForDenseEntities(self, allocator, src_entities)`:
   - Ensures `entity_ids` (and `values_storage` when `!is_zst`) capacity `>= src_entities.len`.
   - Scans `src_entities` for maximum `page_idx` to grow `self.pages` directory if needed (initializing newly exposed slots to `null`), then allocates and `@memset(..., EMPTY)` any missing `Page` referenced by `src_entities`, attaching each initialized empty page into `self.pages` as it is created.
   - If any allocation fails with `error.OutOfMemory`, previously attached all-`EMPTY` pages are owned by `self.pages` (zero memory leaks on `deinit`) and cause zero logical mutation (`count()`, `contains()`, `get()`, `entities()`, `values()`, and `structuralVersion()` remain identical).
2. `commitDenseReplaceAssumeCapacity(self, src_entities, src_values)` (infallible):
   - Clears old sparse slots for `self.entity_ids.items` (`EMPTY`).
   - Copies `src_entities` (and `src_values` if `!is_zst`) via `@memcpy` and updates lengths.
   - Rebuilds sparse slots for `src_entities` (`0..len`).
   - Calls `self.bumpVersion()`.

Public `SparseSet(T).copyFrom(allocator, src)` simply guards `if (self == src) return;`, calls `try self.reserveForDenseEntities(allocator, src.entities())`, and calls `self.commitDenseReplaceAssumeCapacity(src.entities(), src.values())`.

`Snapshot.restore(&world)` runs the reserve phase across `world.generations`, `world.recycled`, and ALL included `world.stores.<field>` before entering the infallible commit phase (which restores registry, commits every included store, clears every excluded store, writes opted-in singletons, restores included `FullOwning` group sizes, resets excluded group sizes to `0`, and synchronizes all group structural versions via `recordGroupVersions`).

`Snapshot.capture(allocator, &world)` similarly reserves `self.generations`, `self.recycled`, and every dense snapshot store buffer BEFORE copying any data or flipping `self.captured = true`.

### 4. Uncaptured Snapshot Sentinel (`captured: bool`)
**Decision:** `Snapshot` carries `captured: bool = false`.
- `Snap.empty` has `captured == false` (`isCaptured() == false`).
- `capture` sets `captured = true` even when capturing a brand-new empty `World` (`next_entity == 0`).
- `restore` returns `error.EmptySnapshot` when `!self.captured`, preventing accidental restoration of an uninitialized rollback ring slot while still allowing restoration of a legitimately captured empty `World`.
- `clearRetainingCapacity()` resets `captured = false` and clears internal `ArrayList`s while keeping heap buffers warm.

### 5. Validated Save/Load Registry Boundary on `World`
**Decision:** Add `EntityRegistryView` (exported from `src/root.zig`) and two methods on `World` (preserving existing `generations`/`recycled` fields with zero breaking changes):
- `pub const EntityRegistryView = struct { next_entity: EntityIdType, generations: []const GenerationType, recycled: []const EntityIdType };`
- `pub fn entityRegistry(self: *const Self) EntityRegistryView`
- `pub fn loadEntityRegistry(self: *Self, gens: []const GenerationType, maybe_recycled: ?[]const EntityIdType) LoadEntityRegistryError!void` where `LoadEntityRegistryError = error{ OutOfMemory, InvalidEntityRegistry }`.

Validation algorithm for `loadEntityRegistry`:
1. `std.debug.assert(!self.reservations_active);`
2. Reject `gens.len > std.math.maxInt(EntityIdType)` (reserves `maxInt` as `SparseSet.EMPTY`).
3. Scan `gens` to count `odd_count`.
4. If `maybe_recycled` is non-null (`rec`):
   - Reject if `rec.len != odd_count`.
   - Verify every `id` in `rec` has `id < gens.len`, `(gens[id] & 1) == 1`, and is unique using a stack bitset (`[128]u64`, covering up to 8,192 entities with zero heap allocations) or a temporary heap `std.DynamicBitSetUnmanaged` when `gens.len > 8192`. By pigeonhole (`rec.len == odd_count` and all distinct valid odd IDs), this proves an exact bijection with all odd-generation slots in O(`gens.len`) time.
5. Reserve `self.generations` capacity `>= gens.len` and `self.recycled` capacity `>= odd_count` before any mutation.
6. Infallible commit: clear all `.entity_store` fields retaining capacity, call `self.groups.resetAll(&self.stores)`, copy `gens` into `self.generations`, set `self.next_entity = @intCast(gens.len)`, and either copy `rec` verbatim or populate `self.recycled` with odd-generation IDs in reverse order (matching `clearEntities()`). Singletons are untouched.

**Alternatives considered:**
- *Allowing `loadEntityRegistry` to preserve existing `.entity_store` contents:* Risks leaving out-of-bounds or stale entity IDs in stores if the loaded registry has fewer entities or different generations. Clearing entity stores first enforces a clean, safe load sequence: `loadEntityRegistry` -> bulk-insert stores -> `syncGroups()`.
- *Requiring `recycled` to always be provided:* Forces disk save formats that don't care about exact LIFO replay order to serialize redundant data. Making `recycled` optional (`?[]const EntityIdType`) supports both minimal disk saves (`null`) and exact deterministic replays (explicit slice).

### 6. Module Organization & Logging
**Decision:** Implement `Snapshot` helper types and comptime option validators in a dedicated `src/snapshot.zig` module (re-exported via `World.Snapshot` in `src/world.zig` and wired into `src/root.zig`'s test block), keeping `src/world.zig` modular and concise. Emit debug/info/warn logs through existing `log.zig` categories (`.world` and `.store`) so release builds strip logging completely and `LogCategory` stays unchanged.

## Risks / Trade-offs

- **[Risk] Shallow-copying a POD singleton that holds a borrowed pointer to heap memory owned outside `World` (no `deinit` on the singleton)** → Mitigation: Singletons are excluded by default (explicit opt-in) and docs clearly specify `.singletons` is for pure value/POD state. Any Zig resource type with `deinit` (including nested fields) is rejected at compile time.
- **[Risk] `SparseSet.reserveForDenseEntities` leaves newly allocated empty sparse pages attached on mid-reserve `OutOfMemory`** → Mitigation: Every attached page is initialized to `EMPTY`, owned by `self.pages`, freed cleanly by `deinit`/`clearAndFree`, and causes zero change to `count()`, `contains()`, `get()`, `entities()`, `values()`, or `structuralVersion()`. Same trade-off as `ArrayList.ensureTotalCapacity` retaining grown buffer capacity on later OOM.
- **[Risk] Large `Snapshot` rings on worlds with thousands of cosmetic entities increase per-tick `@memcpy` volume** → Mitigation: Dense-only capture eliminates sparse-page memory and scatter cost on `capture`; callers can also use `.exclude_stores` for derived caches or place cosmetic entities in a separate `FxWorld`.
- **[Risk] Caller inserts dead/out-of-bounds entity IDs into raw `SparseSet`s after `loadEntityRegistry` during external Save/Load** → Mitigation: Document the safe external load contract (`loadEntityRegistry` -> insert only IDs valid in `world.ref(id)` -> `syncGroups()`); `World.destroyAllInStore` and `SparseSet` already handle raw stores defensively without UB.
