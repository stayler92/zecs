# zecs Backlog

Tracked follow-up items so any new session can pick up a self-contained piece of work without re-auditing the repo.

**Current baseline:** `component-storage`, `world-architecture`, `schedule-execution`, `entities-view-and-query-removal`, and `pong-feedback-fixes` are all implemented and archived into [`openspec/specs/`](openspec/specs/). Prepared for `1.0.0` with a stabilized public `ecs` API, comptime-strippable debug logging (`ecs.log`), multi-mode CI matrix, and runnable gameplay examples.

---

## Priority 1 — Validate in a Real Consumer & Release

### BL-01: Tag & Release `0.3.0`
- **Status:** Done (`0.3.0` released)
- **Why:** `main` contains a full architectural rewrite since `0.2.0` (paged `SparseSet`, `Singleton`, pure-data `World(Config)`, `Commands`, `EventQueue`, `FixedClock`, `Schedule`, `Entities`, query removal, legacy cleanup). Tagging `0.3.0` lets consumers pin a clean milestone.
- **Scope:** Move `[Unreleased]` entries in `CHANGELOG.md` into `0.3.0`, verify `zig build test` in both `Debug` and `ReleaseFast`, check `build.zig.zon` version, and create tag `0.3.0` (no `v` prefix).
- **Entrypoint:** Direct implementation (small chore; no OpenSpec change needed).

### BL-02: Dogfood `zecs` in a Real Game (Pong Prototype)
- **Status:** Done (playable ANSI terminal Pong built on `zecs 0.3.0`)
- **Outcome:** Validated `World`, `SparseSet(T)` + ZST tags, `Singleton(T)`, `FullOwning` / `Group`, subset-typed `Commands`, `EventQueue(T)` + `EventReader`/`EventWriter`, `Entities`, `FixedClock`, multi-stage `SimSchedule` (ST + MT), strictly read-only `RenderSchedule`, and `Debug`/`ReleaseFast` parity. Surfaced comptime branch-quota scaling (fixed), `World.clearEntities()` (`BL-03`, implemented), `World.clearEventQueues()` (`BL-04` partial, implemented), and parallel `Commands.spawn()` ID determinism (`BL-11`, backlogged for deeper design).

---

## Priority 2 — Candidate Game Capabilities (YAGNI-Gated)

*Pick up when a real consumer hits the pain point; start each with `/openspec-explore` or `/openspec-propose`.*

### BL-03: Scene / Level Reset (`World.clearEntities()`)
- **Status:** Done (`World.clearEntities()` implemented in `pong-feedback-fixes`)
- **Outcome:** Implemented $O(\text{next\_entity} + \text{stores})$ capacity-retaining reset that clears all `.entity_store` fields, resets all `FullOwning` groups with synchronized structural versions (zero drift), transitions live even generations to odd, and recycles slots (preventing ABA aliasing of stale `EntityRef`s in singletons) while leaving all `Singleton` resources intact.

### BL-04: Multi-Channel Event Fields (`EventReaderField` / `EventWriterField`)
- **Status:** YAGNI-gated (partial: `World.clearEventQueues()` implemented in `pong-feedback-fixes`)
- **Why:** `EventReader(T)` and `EventWriter(T)` resolve strictly by event type `T` (unlike `ReadField`/`WriteField` and `ReadSingletonField`/`WriteSingletonField`), so a `World` cannot declare two `Singleton(EventQueue(T))` channels of the same event type (e.g. double-buffered `curr`/`prev` or separate buses) and use `EventReader`/`EventWriter` with them without wrapper structs.
- **Dogfooding note (Pong):** Manual stage-placed clearing (`ClearEventsSystem` at the start of `.prepare`) proved ergonomic with `FixedClock` + `RenderSchedule` + audio (events emitted on step *N* stay readable after `SimSchedule` returns across 0-step frames), and `world.clearEventQueues()` removes scene-reset boilerplate. Multi-channel same-type events were not needed in Pong.
- **Key files / specs:** `src/schedule/access.zig`, `src/schedule/conflict_graph.zig`, `src/schedule/schedule.zig`, `openspec/specs/event-and-clock/spec.md`, `openspec/specs/system-access/spec.md`.

### BL-05: Component Teardown / External Handle Lifecycle
- **Status:** YAGNI-gated
- **Why:** `Singleton(T)` auto-calls `deinit()` / `deinit(allocator)` on `World.deinit()`, whereas `SparseSet(T)` is strictly POD value storage (`remove`, `destroyEntity`, and `World.deinit` drop values without running callbacks or destructors). Games storing external handles (physics body IDs, GPU buffers/meshes, looping audio voices) or heap slices inside components need either a documented userland `PendingDestroy` tag convention or an opt-in removal/deinit lifecycle mechanism.
- **Key files / specs:** `src/store/sparse_set.zig`, `src/world.zig`, `openspec/specs/component-storage/spec.md`.

### BL-06: Save / Load, Snapshots & Deterministic Rollback
- **Status:** YAGNI-gated
- **Why:** `world.syncGroups()` already supports bulk raw `SparseSet` loads, but restoring exact `EntityRef` tables (`next_entity`, `generations`, `recycled`) so persisted cross-entity `EntityRef`s stay valid currently requires touching internal `World` fields directly. Netcode rollback or undo/redo would also benefit from a `World` snapshot/clone API.
- **Key files / specs:** `src/world.zig`, `src/entity/constants.zig`, `openspec/specs/world-data-model/spec.md`, `openspec/specs/entity-liveness/spec.md`.

### BL-07: Standalone `ecs.join(...)` Multi-Store Iterator Utility
- **Status:** YAGNI-gated (deferred during `entities-view-and-query-removal`; **validated YAGNI in Pong** — direct `SparseSet` slice loops + `FullOwning` groups had zero friction)
- **Why:** Because each `SparseSet` can belong to at most one `FullOwning` group, hub components like `Position` participate in many ungrouped 2–4 component intersections. If hand-rolled `for` loops start suffering from boilerplate or cardinality inversion across gameplay phases, add a pure local ~120-LOC `ecs.join(.{ .pos = pos, .vel = vel }, .{frozen})` helper with named result fields and dynamic smallest-driver selection — requiring **zero** changes to `World`, `Schedule`, or `ConflictGraph`.
- **Key files / specs:** `src/schedule/access.zig` (consumes existing `Read`/`Write` and `*SparseSet` methods), `openspec/specs/entity-liveness/spec.md`.

### BL-08: Runtime Per-System Profiling Hooks & System Setup Injection
- **Status:** YAGNI-gated
- **Why:** `Schedule.formatPlan()` provides static DAG inspection, but there is no runtime per-system timing callback/hook for frame-budget profiling, and `Schedule.init(allocator)` only invokes `System.init()` or `System.init(allocator)` (external setup dependencies currently flow through `RunCtx` or `Singleton`).
- **Key files / specs:** `src/schedule/schedule.zig`, `src/schedule/executor.zig`, `openspec/specs/schedule-runtime/spec.md`.

### BL-11: Strict ST/MT `EntityRef` ID Determinism under Parallel `Commands.spawn()`
- **Status:** Open (design exploration needed; surfaced in Pong ST-vs-MT parity tests)
- **Why:** While `Schedule` flushes `Commands` and merges `EventWriter` buffers in strict system declaration order at stage boundaries, parallel systems in the same stage that both call `cmds.spawn()` race on `World`'s shared lock-free `EntityReserver`. In Pong's `.reactions` stage (`HitFxSystem` ∥ `ScoreAndServeSystem`), every physics value, score, PRNG state, and group size matched bit-for-bit across ST and MT, *except* `MatchState.active_ball.id` (`21` in ST vs `18` in MT).
- **Design constraint:** Simple per-system placeholder IDs remapped during `flushCommands` cannot rewrite `EntityRef`s that a system immediately stores into a `Singleton` (like `MatchState.active_ball`), another entity's `Target` component, or an `EventWriter`.
- **Candidate directions to explore:**
  1. Opt-in deterministic spawn mode on `Schedule` / `stage` (adding conflict edges between `uses_commands` systems when strict bit-for-bit ST/MT ID parity is required for lockstep/replays).
  2. Per-system pre-allocated/partitioned ID ranges vs keeping the current documented lock-free default.
- **Key files / specs:** `src/entity/reserver.zig`, `src/schedule/conflict_graph.zig`, `src/schedule/schedule.zig`, `openspec/specs/schedule-runtime/spec.md`, `openspec/specs/entity-liveness/spec.md`.

### BL-12: Parent-Child Hierarchies & Cascading Despawn
- **Status:** YAGNI-gated
- **Why:** Basic parent references can live in userland (`Parent { ref: EntityRef }` + `ecs.Entities`), but 2D/3D scene graphs and UI trees eventually hit two sharp edges: topological transform propagation order (`SparseSet` swap-remove scrambles dense order) and cascading child destruction on `World.destroyEntity`.
- **Design constraint:** Full Flecs-style dynamic `(Rel, target)` relationship pair tables conflict with `zecs`'s static comptime `Stores` struct and are out of scope; any future support should stay a lightweight opt-in layer or helper over `EntityRef` + `SparseSet` + `Entities`.
- **Key files / specs:** `src/world.zig`, `src/store/sparse_set_sort.zig`, `openspec/specs/world-data-model/spec.md`, `openspec/specs/entity-liveness/spec.md`.

### BL-13: Change Detection / Dirty Tracking
- **Status:** YAGNI-gated
- **Why:** Tight pure-data sim loops are usually faster recomputing dense slices directly, but selective sync workloads (GPU instance buffers, spatial hashes / BVHs, UI trees, network delta compression) benefit from processing only entities whose components changed this tick.
- **Design constraint:** `Write(T).valuesMut()` returns a raw `[]T` for zero-overhead iteration, so automatic per-element write interception would compromise core slice ergonomics. Candidate `zecs`-native shapes: documented userland ZST `Dirty` tag (`SparseSet(struct {})`), coarse store-level change ticks, or an opt-in dirty-bitset sidecar.
- **Key files / specs:** `src/store/sparse_set.zig`, `src/schedule/access.zig`, `openspec/specs/component-storage/spec.md`, `openspec/specs/system-access/spec.md`.

---

## Priority 3 — Polish & Verification

### BL-09: Add `ReleaseFast` & Formatting Checks to CI / `build.zig`
- **Status:** Done (in `1.0.0` prep)
- **Outcome:** Updated `.github/workflows/ci.yml` with a dedicated `zig fmt --check .` job and a build-mode test/example matrix across `Debug`, `ReleaseSafe`, `ReleaseFast`, and `ReleaseSmall`, plus explicit `-Denable_logging=false` (Debug) and `-Denable_logging=true` (ReleaseFast) runs.

### BL-10: Gameplay-Shaped Example (`DeathSystem` + `Target` + `Commands`)
- **Status:** Done (in `1.0.0` prep)
- **Outcome:** Added `examples/combat.zig` (wired into `zig build example`) demonstrating `ecs.Entities` target dereferencing, `DeathSystem` with `*ecs.Commands(ecs.Empty)`, `LootDropSystem` with subset-typed `*ecs.Commands(LootStores)`, `EventQueue` stage handoff, ABA-safe generation recycling, and `World.clearEntities()`.
