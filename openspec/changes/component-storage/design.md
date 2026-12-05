# Design

## Context

See `proposal.md` for motivation and scope. `zecs` targets Zig 0.17 (`build.zig.zon`), where `std.ArrayList` and `std.AutoHashMapUnmanaged` follow the unmanaged allocator convention. `World` allocates dense, recycled `EntityIdType` values starting from `0` and tracks entity liveness through a per-ID `generations` table paired with `EntityRef`. Currently `Stores` on `World` hosts both ECS component stores (`SparseSet`, `Singleton`) and world-level helpers (`CommandQueues`, `InputState`).

## Goals / Non-Goals

**Goals:**
- Deliver O(1) non-hashing random access and tight SoA dense iteration from a single `SparseSet(T)` implementation.
- Make memory safety explicit: zero-cost ZST payloads, always-const entity ID slices, strong OOM atomicity, debug mutation-during-iteration assertions, and `EntityRef` enforcement at the `World` boundary.
- Align lifecycle and naming with Zig 0.17 unmanaged idioms while keeping systems decoupled, const-correct (`*` vs `*const`), and unit-testable without a `World`.
- Keep the store contract clean and explicit (`store_kind`, `Elem`, `swapDense`, `indexOf`) so future specialized stores (e.g., buffered history stores) can integrate without duck-typing.

**Non-Goals:**
- Redesigning `query` to accept standalone store pointers instead of `&world.stores` (future change; this change aligns `query.zig` with the new `SparseSet(T)` contract and adds mutation assertions).
- Implementing buffered/history stores (`BufferedSparseSet`) or change-detection metadata on `Singleton(T)` in this change.
- Changing `World`'s pinned in-place `init` model.

## Decisions

### D1: Paged Sparse Array Layout for `SparseSet(T)`
- **Choice**: Store sparse mappings as `pages: std.ArrayList(?*Page)` where `Page = [PAGE_SIZE]EntityIdType`, `PAGE_SIZE = 1024` (`PAGE_SHIFT = 10`, `PAGE_MASK = 1023`), and `EMPTY = std.math.maxInt(EntityIdType)`. Lookup computes `page_idx = entity_id >> PAGE_SHIFT` and `offset = entity_id & PAGE_MASK`.
- **Rationale**: For `EntityIdType = u32`, one page is `4096` bytes (1 standard OS page). At 100k entities, the page directory is ~784 bytes (fits in L1 cache) and lookup is two indexed loads with zero hashing or probing. A rare component on 1 entity allocates 1 page (4 KiB) instead of 400 KiB. Existing page pointers never move when the directory grows.
- **Alternatives considered**:
  - *HashMap (`AutoHashMapUnmanaged`)*: Rejected — pays hashing/probing on every `get`, `contains`, `remove`, and twice per `swapDense`.
  - *Flat array (`DenseSparseSet`)*: Rejected — allocates `O(max_entity_id)` per store regardless of component sparsity and required `tickPressurePass` to avoid release-mode UB.
  - *Smaller page size (256 entries = 1 KiB)*: Reasonable alternative if ultra-many rare components become a memory bottleneck; isolated to a single comptime constant so it can be tuned later without changing the spec.
- **Sentinel guard**: Reject `entity_id == EMPTY` (`std.math.maxInt(EntityIdType)`) with `error.InvalidEntityId` so passing `EntityRef.invalid.id` can never trigger a multi-megabyte page directory allocation. Derive all dense indices from `EntityIdType` (removing hardcoded `u32` casts).

### D2: Unmanaged Allocator Convention
- **Choice**: `SparseSet(T)` stores no `std.mem.Allocator`. Callers initialize via `SparseSet(T).empty` and pass `allocator` only to allocating/freeing operations (`insert`, `ensureTotalCapacity`, `clearAndFree`, `deinit`). Non-allocating operations (`contains`, `get`, `getMut`, `indexOf`, `count`, `entities`, `values`, `valuesMut`, `remove`, `clearRetainingCapacity`, `swapDense`) take no allocator.
- **Rationale**: Matches Zig 0.17 stdlib (`ArrayList`, `AutoHashMapUnmanaged`), makes heap allocation visually explicit at callsites, eliminates redundant allocator fields across stores, and keeps read/update/remove systems allocator-free.
- **Alternatives considered**: Managed `init(allocator)` — slightly shorter at direct `insert` callsites, but hides allocations and diverges from Zig 0.17 conventions.

### D3: Zero-Sized Type (ZST) Comptime Layout
- **Choice**: Detect `const is_zst = @sizeOf(T) == 0;` at comptime. When `is_zst` is true, `values_storage` has type `void` instead of `std.ArrayList(T)`. `insert`, `remove`, `swapDense`, `ensureTotalCapacity`, `clearRetainingCapacity`, `clearAndFree`, and `deinit` skip all value-buffer operations at comptime. `values()` and `valuesMut()` return a zero-sized slice of length `entity_ids.items.len` backed by a properly aligned dummy zero-sized address, and `get(id)` / `getMut(id)` return a non-null pointer to a zero-sized `T` when present.
- **Rationale**: Tag components (`const Poisoned = struct {};`) pay zero heap bytes for payload while working uniformly with `entities()`, `get()`, `query`, and `FullOwningGroup`.

### D4: Strong OOM Atomicity in `SparseSet.insert`
- **Choice**: Execute `insert(allocator, entity_id, value)` in strict check → reserve → commit phases:
  1. If `entity_id == EMPTY`, return `error.InvalidEntityId`.
  2. If `page_idx < pages.items.len` and `pages.items[page_idx]` is non-null and `page[offset] != EMPTY`, overwrite `values[dense_idx]` (when `!is_zst`) and return immediately (zero allocation, no version bump, no group hook).
  3. Reserve dense capacity: `try entity_ids.ensureUnusedCapacity(allocator, 1)` and (when `!is_zst`) `try values.ensureUnusedCapacity(allocator, 1)`.
  4. Reserve page directory capacity if `page_idx >= pages.items.len`: `try pages.ensureTotalCapacity(allocator, page_idx + 1)`.
  5. Allocate sparse page if missing: `const new_page = try allocator.create(Page); @memset(new_page, EMPTY);`. (If this fails, dense capacity may have grown, which is harmless, while logical length, `pages.items.len`, sparse mappings, and version remain completely unchanged.)
  6. Infallible commit: extend `pages.items` with `null` up to `page_idx + 1` (capacity already guaranteed) and install `new_page` if created, `entity_ids.appendAssumeCapacity(entity_id)`, `values.appendAssumeCapacity(value)` (when `!is_zst`), set `page[offset] = dense_idx`, bump debug structural version, and invoke `group_hook.on_after_insert` if present.
- **Rationale**: Eliminates partial writes, leaked pages, premature version increments, and spurious group hooks on `error.OutOfMemory`.

### D5: Debug-Only Structural Version Tracking
- **Choice**: Define `const track_mutations = builtin.mode.runtimeSafety();` (matching `src/group/group.zig`). Store `structural_version: if (track_mutations) usize else void = if (track_mutations) 0 else {},`. Increment only on committed structural changes (`insert` of a new entity, `remove` of a present entity, `clearRetainingCapacity`, `clearAndFree`, `clearRetainingCapacityUnchecked`).
- **Integration**: `query` and `queryExclude` capture each included/excluded store's `structural_version` upon construction and assert equality on every `next()` step when `track_mutations` is true.
- **Rationale**: Turns the previously dead `mutation_count` field into an active debug safety net at zero byte and cycle cost in `ReleaseFast` / `ReleaseSmall`.

### D6: Runtime `?GroupHook` and Immutable `entities()`
- **Choice**: Retain optional `group_hook: ?GroupHook = null` on `SparseSet(T)`. `entities()` returns `[]const EntityIdType`, and `FullOwningGroup.groupSlice().entities` is updated from `[]EntityIdType` to `[]const EntityIdType`. Direct `clearRetainingCapacity()` / `clearAndFree(allocator)` panic if `group_hook != null`; `GroupRuntime` calls `clearRetainingCapacityUnchecked()`.
- **Rationale**: Keeps a single `SparseSet(T)` type across grouped and ungrouped stores so reusable systems take `*SparseSet(T)` / `*const SparseSet(T)` regardless of group membership.
- **Alternatives considered**: Separate comptime-parameterized hooked vs unhooked `SparseSet` types — rejected because it splits the Zig type of grouped vs ungrouped stores and breaks system composability.

### D7: `Singleton(T)` and Explicit Comptime `StoreKind`
- **Choice**: Define `pub const StoreKind = enum { entity_store, singleton };` (exported from `src/store/store_kind.zig` or `src/store/sparse_set.zig` and re-exported in `src/root.zig`).
  - `SparseSet(T)` declares `pub const store_kind: StoreKind = .entity_store; pub const Elem = T;`.
  - `Singleton(T)` (in `src/store/singleton.zig`) declares `pub const store_kind: StoreKind = .singleton; pub const Elem = T;` and holds a single field `value: T`.
  - `Singleton(T).init(allocator)` resolves at comptime in order:
    1. `@typeInfo(T) == .optional` → `.{ .value = null }`
    2. `@hasDecl(T, "empty")` → `.{ .value = T.empty }`
    3. `@hasDecl(T, "init")` → `.{ .value = T.init(allocator) }`
    4. Default-initializable struct (all fields have default values) → `.{ .value = .{} }`
    5. Otherwise → `@compileError(...)` guiding the user to add defaults, `init`, or use `Singleton(?T)`.
  - `Singleton(T).initValue(v: T)` constructs `.{ .value = v }` directly (ideal for unit tests).
  - `Singleton(T).deinit(self: *Self, allocator: std.mem.Allocator)` checks `@hasDecl(T, "deinit")` (and unwraps `?U` if an optional inner type declares `deinit`, calling it when non-null): 1-parameter `deinit(*T)` calls `deinit()`, 2-parameter `deinit(*T, Allocator)` calls `deinit(allocator)`.
  - Accessors: `get(*const Self) *const T`, `getMut(*Self) *T`, `set(*Self, T) void`.
- **Rationale**: Zero runtime/memory overhead (`@sizeOf(Singleton(T)) == @sizeOf(T)`), eliminates forced `.?` unwraps via native `Singleton(?T)`, and prevents duck-typing collisions in `World`.

### D8: `World` Lifecycle, `EntityRef` Boundary, and Consumer Alignment
- **Choice**:
  - `World.init(self, allocator)` initializes each `Stores` field: if `store_kind == .entity_store` → `FType.empty`; else if `store_kind == .singleton` → `FType.init(allocator)`; else (non-core helpers like `CommandQueues` / `InputState`) → `FType.init(allocator)` if declared, else `.empty` if declared, else `.{}`.
  - `World.deinit(self)` calls `deinit(self.allocator)` when `FType.deinit` takes 2 params (all `SparseSet` and `Singleton` stores) and `deinit()` when it takes 1 param (legacy managed helpers like `CommandQueues` / `InputState`).
  - `World.clearEntityComponents(self, id)` sweeps **only** fields with `@hasDecl(FType, "store_kind") and FType.store_kind == .entity_store`.
  - `World.addComponent(self, ref: EntityRef, store: anytype, value: anytype) !void` checks `if (!self.isAlive(ref)) return error.StaleEntity;` and calls `try store.insert(self.allocator, ref.id, value);`.
  - `World.removeComponent(self, ref: EntityRef, store: anytype) void` checks `if (!self.isAlive(ref)) return;` and calls `_ = store.remove(ref.id);`.
  - Remove `World.runMemoryPressurePass()` and its calls inside `World.tick()` and `World.createEntity()`.
  - Update `src/entity/constants.zig` `getComponent` to accept any entity store pointer (`store: anytype`) instead of `ComponentStore(T)`, preserving receiver constness (`get` vs `getMut`).
  - Update `src/query/query.zig`: resolve stores by `store_kind == .entity_store` and `StoreType.Elem == C`; remove redundant `has(eid)` + `get(eid)` double lookup (use direct index on the driver store and single `getMut(eid)`/`get(eid)` probe on non-driver stores); assert debug `structural_version` on every `next()`.
  - Update `src/store/sparse_set_sort.zig` to use `store.indexOf(entity).?` and `store.swapDense(i, j)`.
  - Update `examples/movers.zig` for unmanaged `insert` / `get`, and update `examples/render_observer.zig` to use `SparseSet` directly (removing `RingBufferedSparseSet` and `ComponentStore` usage). Keep `World.advanceRingBuffers()` as a comptime-optional hook for future buffered stores, verified via a lightweight mock store in `world.zig` tests.

## Risks / Trade-offs

- **[Sparse page directory growth on arbitrary huge entity IDs]** → Document that `SparseSet(T)` expects dense, recycled entity IDs starting from `0` (as produced by `World`), and reject `std.math.maxInt(EntityIdType)` with `error.InvalidEntityId`.
- **[Unmanaged `insert` requires an `Allocator` in spawning systems]** → Systems that only read, mutate in place (`getMut`/`valuesMut`), or `remove` need no allocator; `World.addComponent` supplies `world.allocator`; spawning systems explicitly declare `allocator: std.mem.Allocator` (bound from `world.allocator` in `init`), making allocation dependencies visible.
- **[Breaking removal of `RingBufferedSparseSet`, `DenseSparseSet`, `DoubleBufferedSparseSet`, `ComponentStore`, `SingletonStore`]** → Intentional pre-1.0 cleanup; all in-repo callers, tests, and examples are updated atomically in this change, and the explicit `store_kind` / `swapDense` / `indexOf` contract keeps re-adding specialized stores straightforward later.
- **[4 KiB page granularity on rare components]** → Negligible for typical desktop/server games (100 rare component types = 400 KiB); `PAGE_SIZE` is an internal comptime constant that can be adjusted or parameterized later if memory-constrained targets require it.
