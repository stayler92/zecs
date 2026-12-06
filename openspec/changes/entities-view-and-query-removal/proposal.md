# Proposal

## Why

Scheduled systems in `zecs` currently face a day-1 ergonomic gap: `Read(T)`, `Write(T)`, and `Group` expose raw `EntityIdType` (`u32`) handles, while `Commands` (`destroy`, `add`, `remove`) and cross-entity references (`Target`, `Parent`, `Owner`) require generational `EntityRef` handles (`{ id, gen }`), yet no read-only entity-liveness view exists for `Schedule` systems. At the same time, `World.generations` uses the same generation counter whether an ID is alive or waiting in `recycled`, which would allow upgrading a dead ID to a future generation and causes uncommitted recycled `Commands.spawn()` handles to report `isAlive == true` before `commitReservations()`.

Meanwhile, `Query` and `QueryExclude` duplicate ~750 lines across `src/query/query.zig` and `src/schedule/`, provide zero additional scheduling information to `ConflictGraph` beyond separate `Read`/`Write` views, and force unnamed `row.c0`/`row.c1` fields. Removing queries under YAGNI and introducing a minimal read-only `ecs.Entities` view backed by even/odd generations closes the entity-liveness gap while making the schedule and codebase significantly leaner.

## What Changes

- Add a minimal read-only `ecs.Entities` access view for `Schedule` systems providing `isAlive(ref) -> bool`, `deref(ref) -> ?EntityIdType`, and `ref(id) -> ?EntityRef`, backed by `world.generations.items` with zero conflict edges against non-exclusive systems and full compatibility with `is_read_only` schedules (e.g. `RenderSchedule`).
- Add `world.ref(id) -> ?EntityRef` on `World` to mirror `ecs.Entities` for exclusive `*World` systems and direct `World` callers.
- **BREAKING**: Adopt an even/odd generation invariant across `World`, `EntityReserver`, `entity/constants.zig`, and `ecs.Entities` (`even` = alive, `odd` = dead/recycled):
  - `createEntity` allocates fresh IDs at generation `0` (even) and bumps recycled IDs from odd to even (`+%= 1`).
  - `destroyEntity` bumps live IDs from even to odd (`+%= 1`) before pushing to `recycled`.
  - `EntityReserver.reserve` returns `generations[id] +% 1` (even) for recycled slots without mutating `generations`, and `EntityReserver.commit` bumps popped recycled slots to even atomically after fallible growth succeeds.
  - `isAlive` requires `(ref.gen & 1) == 0` in addition to bounds and equality checks, so both fresh and recycled uncommitted reservations consistently report `isAlive == false` until `commitReservations()`, and `ref(id)` returns `null` for dead/recycled or out-of-bounds IDs.
- **BREAKING**: Remove `Query` and `QueryExclude` completely under YAGNI:
  - Delete `src/query/query.zig` and remove `query`, `queryExclude`, and `makeQueries` exports from `src/root.zig`.
  - Remove `Query`, `QueryExclude`, `QueryView`, and `.query`/`.query_ptr` handling from `src/schedule/access.zig`, `src/schedule/conflict_graph.zig`, `src/schedule/schedule.zig`, and `src/root.zig`.
  - Update `examples/render_observer.zig` and unit tests to iterate directly via `Read`/`Write` slices and `Group` views.

## Capabilities

### New Capabilities
- `entity-liveness`: Even/odd generational entity liveness across `World`, `EntityReserver`, and the read-only `ecs.Entities` schedule view (`isAlive`, `deref`, `ref`), with direct `Read`/`Write` and `Group` iteration replacing schedule and standalone query iterators.

### Modified Capabilities
<!-- No archived specs exist under openspec/specs/ yet. Note: removing Query and QueryExclude supersedes the `Typed Query and QueryExclude system views` requirement in the pending unarchived `schedule-execution` change (`system-access`), and even/odd generations refine `Atomic entity ID reservation on World` in the pending unarchived `world-architecture` change (`world-data-model`). -->

## Impact

- **Removed files**: `src/query/query.zig`.
- **Core files modified**:
  - `src/entity/constants.zig` (shared even/odd `isAlive` and `refOf` slice helpers)
  - `src/entity/reserver.zig` (even/odd generation bump on reserve/commit, OOM-safe commit order, updated tests)
  - `src/world.zig` (even/odd `createEntity`/`destroyEntity`, `world.ref(id)`, remove `query_mod` import & query test)
  - `src/schedule/access.zig` (add `Entities` view, remove `Query`/`QueryExclude`/`QueryView`)
  - `src/schedule/conflict_graph.zig` (support `Entities` param with zero store conflicts & `is_read_only = true`, remove `.query`/`.query_ptr`)
  - `src/schedule/schedule.zig` (dispatch `Entities` from `world.generations.items`, remove `QueryHoldersType`/cursors/`.query`/`.query_ptr`)
  - `src/root.zig` (export `Entities`, remove `query`/`queryExclude`/`makeQueries`/`Query`/`QueryExclude`)
- **Examples updated**: `examples/render_observer.zig` (direct `Read(Position)` + `Read(Sprite)` loop instead of `ecs.Query`).
- **Out of scope**: Re-introducing a standalone `ecs.join` helper (deferred under YAGNI; can be added later with zero `Schedule`/`ConflictGraph` coupling), `World.clearEntities()`, component teardown hooks, or retiring legacy `ThrottledSystem`.
