# Tasks

## 1. Even/Odd Generational Liveness & `World.ref`

- [x] 1.1 Add `isAliveSlice` and `refOfSlice` even/odd generation helpers in `src/entity/constants.zig` (requiring `(gen & 1) == 0` for live handles), delegate `isAlive` to `isAliveSlice`, and verify with unit tests covering live even generations, dead odd generations, `EntityRef.invalid`, and out-of-bounds IDs (`zig build test`).
- [x] 1.2 Update `src/entity/reserver.zig` so `reserve()` returns `generations[id] +% 1` (even) for recycled slots without mutating `generations`, and `commit()` extends `generations` first (OOM-safe) before bumping popped recycled slots from odd to even; update and add tests verifying pre-commit `isAlive == false` for both recycled and fresh reservations, OOM-safe rollback, and concurrent multi-threaded reservations (`zig build test`).
- [x] 1.3 Update `src/world.zig` so `createEntity()` bumps recycled slots from odd to even, `destroyEntity()` bumps live slots from even to odd, `isAlive()` delegates to `constants.isAliveSlice`, and `world.ref(id) -> ?EntityRef` delegates to `constants.refOfSlice`; update generation assertions and add unit tests for even->odd->even lifecycle, forged odd handles, and `world.ref` on live/dead/out-of-bounds IDs (`zig build test`).

## 2. `ecs.Entities` View & `Query` Removal

- [x] 2.1 Add `Entities` (`zecs_access_kind = .entities`, `isAlive`, `deref`, `ref`) to `src/schedule/access.zig`, remove `Query`, `QueryExclude`, `QueryView`, and query normalization helpers, and add unit tests covering `Entities` live/stale/dead/out-of-bounds behavior and read-only surface (`zig build test`).
- [x] 2.2 Update `src/schedule/conflict_graph.zig` to recognize `Entities` (`ParamKind.entities`) with zero store conflict edges, `is_read_only = true`, and rejection when combined with exclusive `*World`, while removing `.query`/`.query_ptr`, `isQueryType`, and `recordQueryAccess`; update aliasing tests and add conflict-graph tests verifying `Entities` parallelism, exclusive `*World` serialization, and `*World` + `Entities` compile-error rejection (`zig build test`).
- [x] 2.3 Update `src/schedule/schedule.zig` to bind `Entities.init(env.world.generations.items)` during stage dispatch and remove `QueryHoldersType`, `cursors`, `query_holders`, and `.query`/`.query_ptr` branches; migrate `DamageSystem` test to `Write(Health)` and add single- and multi-threaded schedule tests verifying `DeathSystem` (`Entities` + `Read(Health)` + `Commands.destroy`), safe `Target` dereferencing (`Entities.deref`), and `Entities` inside a strictly read-only `RenderSchedule` (`zig build test`).

## 3. Standalone Query Removal, Root Exports & Integration Verification

- [x] 3.1 Delete `src/query/query.zig`, remove `query_mod` import and standalone query test from `src/world.zig`, and update `src/root.zig` to export `Entities` and remove `query`, `queryExclude`, `makeQueries`, `Query`, `QueryExclude`, and the `query/query.zig` test import, asserting both presence and absence in the root export test (`zig build test`).
- [x] 3.2 Update `examples/render_observer.zig` to replace `ecs.Query(.{ ecs.Read(Position), ecs.Read(Sprite) })` with direct `pos: ecs.Read(Position)` and `sprite: ecs.Read(Sprite)` iteration and verify `zig build example` builds and runs cleanly.
- [x] 3.3 Run full repository verification (`zig fmt --check .`, `zig build test`, `zig build example`) and confirm zero formatting issues, zero leaks, and all tests passing.
