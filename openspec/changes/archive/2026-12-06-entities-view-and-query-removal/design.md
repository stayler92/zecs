# Design

## Context

See [proposal.md](proposal.md) for motivation and scope.

Today in `zecs`:
- `World` (`src/world.zig`) stores `generations: std.ArrayList(GenerationType)` and `recycled: std.ArrayList(EntityIdType)`. `destroyEntity` increments `generations[id]` once and pushes `id` onto `recycled`; `createEntity` pops `id` and reuses `generations[id]` without incrementing again. As a result, `generations[id]` cannot distinguish a live slot from a recycled slot.
- `EntityReserver` (`src/entity/reserver.zig`) snapshots `recycled.items` and `generations.items` as read-only slices for lock-free concurrent `reserve()` calls during a `Schedule` stage, then reconciles `recycled`, `generations`, and `next_entity` in `commit()`.
- `Schedule` (`src/schedule/schedule.zig`) and `ConflictGraph` (`src/schedule/conflict_graph.zig`) have no `Entities` parameter view, while maintaining ~750 lines of duplicate `Query` / `QueryExclude` machinery across `src/query/query.zig`, `src/schedule/access.zig`, `src/schedule/conflict_graph.zig`, and `src/schedule/schedule.zig`.

## Goals / Non-Goals

**Goals:**
- Make `generations[id]` self-describing for liveness with zero extra memory or allocations.
- Guarantee consistent `isAlive == false` for all uncommitted `EntityReserver` reservations (both fresh and recycled).
- Expose a zero-conflict, read-only `ecs.Entities` view to scheduled systems (and `world.ref(id)` on `World`) with minimal API surface (`isAlive`, `deref`, `ref`).
- Delete all standalone and schedule `Query` / `QueryExclude` machinery so `Schedule` and `ConflictGraph` stay minimal and uniform.

**Non-Goals:**
- Adding a standalone `ecs.join` iterator utility (deferred under YAGNI; can be added later as a pure userland/helper module with zero `World`/`Schedule`/`ConflictGraph` changes).
- Adding convenience lookup wrappers like `entities.get(ref, store_view)` (callers compose `entities.deref(ref)` with `store.get(id)`).
- Adding `World.clearEntities()`, component teardown hooks, or retiring `ThrottledSystem` (separate changes).

## Decisions

### 1. Even/odd generation encoding (`even = alive`, `odd = dead`)

**Choice:** Encode liveness in bit 0 of `GenerationType` (`u32`):
- Fresh entity (`createEntity` / `commit` of fresh ID): generation `0` (even).
- `destroyEntity(ref)`: `generations[ref.id] +%= 1` (even -> odd), then append `ref.id` to `recycled`.
- Recycled reuse in `createEntity()`: pop `id` from `recycled`, assert `(generations[id] & 1) == 1`, `generations[id] +%= 1` (odd -> even), return `.{ .id = id, .gen = generations[id] }`.
- Recycled reuse in `EntityReserver.reserve()`: CAS-pop `id` from `recycled[0..recycled_cursor]`, read odd `g = self.generations[id]`, return `.{ .id = id, .gen = g +% 1 }` (even). `generations` is never mutated during the reservation window.
- `EntityReserver.commit(...)`:
  1. Reserve/grow `generations` first: `if (extra > 0) try generations.appendNTimes(allocator, 0, extra);` (only fallible step).
  2. Infallible commit: for each `id` in `recycled.items[new_recycled_len..]`, assert `(generations.items[id] & 1) == 1` and bump `generations.items[id] +%= 1` (odd -> even); then shrink `recycled.items.len = new_recycled_len`, set `next_entity.* = new_next`, clear slices.
- Shared slice helpers in `src/entity/constants.zig`:
  - `isAliveSlice(generations: []const GenerationType, ref: EntityRef) bool`: `ref.id < generations.len and (ref.gen & 1) == 0 and generations[ref.id] == ref.gen`.
  - `refOfSlice(generations: []const GenerationType, id: EntityIdType) ?EntityRef`: returns `null` if `id >= generations.len` or `(generations[id] & 1) != 0`, else `.{ .id = id, .gen = generations[id] }`.
  - Existing `constants.isAlive(generations: *const ArrayList(GenerationType), ref)` delegates to `isAliveSlice(generations.items, ref)`.
  - `EntityRef.invalid` (`id = maxInt(u32), gen = maxInt(u32)`) has odd `gen`, so it is doubly rejected by `isAliveSlice`.

**Alternatives considered:**
- *Separate `alive` bitset on `World`*: extra heap allocation, extra slice to snapshot in `EntityReserver` and pass into `Entities`, extra bookkeeping on every create/destroy/commit. Rejected because bit 0 of `u32` gives the exact same O(1) property for zero bytes.
- *Keeping `0, 1, 2...` generations without liveness bit*: makes `ref(id)` unsafe on dead/recycled IDs and leaves recycled uncommitted spawns inconsistent (`isAlive == true`) vs fresh spawns (`isAlive == false`). Rejected.

### 2. `ecs.Entities` schedule view and `ConflictGraph` integration

**Choice:** Define `pub const Entities = struct { ... }` in `src/schedule/access.zig`:
- Declares `pub const zecs_access_kind: AccessKind = .entities;` and `pub const is_write = false;`.
- Holds `generations: []const GenerationType`.
- Methods: `init(generations: []const GenerationType) Entities`, `isAlive(self, ref) bool`, `deref(self, ref) ?EntityIdType`, `ref(self, id) ?EntityRef`.
- In `ConflictGraph` (`src/schedule/conflict_graph.zig`):
  - Add `.entities` to `ParamKind` (and `AccessKind`).
  - Reject combining `Entities` with exclusive `*World` (same rule as all other access views).
  - Set `has_store_or_cmd_access = true`, do **not** clear `is_read_only`, and set **no** store read/write conflict bits.
  - Because `world.generations.items` is immutable throughout a non-exclusive stage (including concurrent `EntityReserver.reserve()` calls), and exclusive `*World` already conflicts unconditionally with every other system in the stage (`metas[i].is_exclusive or metas[j].is_exclusive`), `Entities` is race-free with all parallel systems.
- In `Schedule` (`src/schedule/schedule.zig`):
  - Dispatch `.entities` via `access.Entities.init(env.world.generations.items)`.
  - Works identically on `*World` and `*const World` (`RenderSchedule`).

**Alternatives considered:**
- *Pass `*const std.ArrayList(GenerationType)`*: unnecessary double indirection compared to a `[]const GenerationType` slice, which is immutable for the duration of the dispatch.
- *Expose `Entities` as `ReadEntities`*: there is no `WriteEntities` counterpart (structural entity lifecycle goes through `*Commands` or `*World`), so `ecs.Entities` is shorter and unambiguous.

### 3. Complete removal of `Query` and `QueryExclude` (YAGNI)

**Choice:** Delete `src/query/query.zig` and remove all `.query` / `.query_ptr` code paths from:
- `src/schedule/access.zig`: remove `.query` from `AccessKind`, remove `normalizeIncludeDescriptors`, `validateQueryIncludeDescriptor`, `normalizeExcludeDescriptors`, `normalizeOneExclude`, `QueryView`, `Query`, `QueryExclude`, and their unit tests.
- `src/schedule/conflict_graph.zig`: remove `.query` / `.query_ptr` from `ParamKind`, remove `isQueryType` and `recordQueryAccess`, remove `*Query(...)` branch in pointer classification and `.query` branch in access descriptor switch, update aliasing tests to use `Read`/`Write`/`Group`.
- `src/schedule/schedule.zig`: remove `QueryHoldersType`, remove `cursors` and `query_holders` stack locals in `dispatch`, remove `.query` / `.query_ptr` dispatch branches, update `DamageSystem` test to use `ecs.Write(Health)`.
- `src/world.zig`: remove `query_mod` import and the standalone `query & queryExclude` test.
- `src/root.zig`: export `Entities`, remove `query`, `queryExclude`, `makeQueries`, `Query`, `QueryExclude`, and remove `_ = @import("query/query.zig");` from the test block; update root export test assertions.
- `examples/render_observer.zig`: replace `ecs.Query(.{ ecs.Read(Position), ecs.Read(Sprite) })` with `pos: ecs.Read(Position), sprite: ecs.Read(Sprite)` iterating `sprite.entities()` and `sprite.values()` with `pos.get(eid)`.

**Alternatives considered:**
- *Keep a local `ecs.join` helper now*: zero-coupling and easy to add later, so deferring it under YAGNI avoids speculating on API shape before real game code asks for it.

## Risks / Trade-offs

- **Generation wraparound capacity halved ($2^{32} \to 2^{31}$ recycles per slot)** → Still ~2.14 billion destroy/recreate cycles on a single entity ID (~1.1 years at 60 FPS on the exact same slot); acceptable for `u32`, and `GenerationType` remains a single constant in `src/entity/constants.zig`.
- **Breaking removal of `Query` / `QueryExclude` and generation numbering change (`1` → `2` on first recycle)** → `zecs` is `0.x` unstable with no external pinned consumers yet; updating all internal tests and examples in the same change keeps everything green.
- **Unarchived pending changes (`world-architecture`, `schedule-execution`) reference removed `Query` and pre-even/odd generation behavior** → Documented explicitly in `proposal.md` so archiving order or follow-up spec sync stays clear.
