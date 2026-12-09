# zecs Backlog

Tracked follow-up items so any new session can pick up a self-contained piece of work without re-auditing the repo.

**Current baseline:** `component-storage`, `world-architecture`, `schedule-execution`, `entities-view-and-query-removal`, `pong-feedback-fixes`, and `world-snapshots-and-save-load` are all implemented and archived into [`openspec/specs/`](openspec/specs/). `1.2.0` builds on `1.1.0` with capacity-retaining `SparseSet.copyFrom`, dense-only deterministic `World.Snapshot`, and validated Save/Load entity registry inspection/loading (`World.entityRegistry` / `World.loadEntityRegistry`).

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

### BL-14: Dogfood `zecs 1.0.0` in a Graphical Game (Pac-Man + C `raylib`)
- **Status:** Done (classic 28x31 Pac-Man built on `zecs 1.0.0` + C `raylib 6.2` on Zig `0.17.0`)
- **Outcome:** Validated zero-friction `zig fetch` package integration, headless sim / platform render separation, `MergeStructs` with two disjoint `FullOwning` groups (`movers` + high-churn `timed_fx`), duplicate `Vec2` component fields via `ReadField`/`WriteField` + `FixedClock.alpha()` interpolation, 5 ZST tags + narrow subset `Commands`, conflict-free parallel `.reactions` stage with exact ST-vs-MT parity (600-tick gameplay & simultaneous multi-spawner tests in Debug and `ReleaseFast`), `World.clearEntities()` + `World.clearEventQueues()`, `RenderSchedule.is_read_only` + `.main_thread`, `comptime Schedule.formatPlan()`, and comptime-strippable `ecs.log`.
- **Backlog impact:** Promoted `BL-07` (`ecs.join`) and surfaced `BL-15`, `BL-16`, and `BL-17` (all four now implemented); confirmed `BL-05`, `BL-08`, and `BL-13` remain low-urgency / YAGNI-gated and `BL-11` is non-blocking for normal gameplay.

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
- **Dogfooding note (Pac-Man):** Low urgency for 2D arcade games — keeping GPU (`MazeCache` / `rl.RenderTexture2D`) and audio (`PlatformAudio` / `[8]rl.Sound`) handles outside `World` with explicit dirty-key checks and post-step event draining kept `World` 100% pure-data and headless-testable without hooks. Reactive teardown hooks are primarily valuable when many individual entities own external handles that must be released on `destroyEntity`.
- **Dogfooding note (zecs-net 0.1.0):** Evaluated adding a per-frame destroyed-entity / structural-removal observer log for `ServerNet` despawn detection and rejected it for `zecs` core — `World` has no frame/tick boundary or single-consumer drain ownership, and `SparseSet.remove()` / `World.removeComponent()` are intentionally infallible and non-allocating (a lossy fixed ring would break reliable replication). Scanning `NetEntityMap` + `replicated` is $O(\text{replicated})$ and lossless; optimize `NetEntityMap` storage inside `zecs-net` if it ever profiles hot.
- **Key files / specs:** `src/store/sparse_set.zig`, `src/world.zig`, `openspec/specs/component-storage/spec.md`.

### BL-06: Save / Load, Snapshots & Deterministic Rollback
- **Status:** Done (implemented `SparseSet.copyFrom`, `World.Snapshot`, and `World.entityRegistry` / `World.loadEntityRegistry` in `world-snapshots-and-save-load`)
- **Outcome:** Added capacity-retaining `SparseSet(T).copyFrom(allocator, src)` (exact dense order, ZST support, self-copy no-op, strong OOM atomicity), dense-only `World.Snapshot(options)` (`src/snapshot.zig` with `.singletons` POD opt-in, recursive `deinit` rejection, `.exclude_stores` clear-on-restore with `FullOwning` group-split rejection, zero-alloc steady-state capture/restore, `error.EmptySnapshot`, and strong OOM atomicity), and sanctioned Save/Load entity registry hooks (`EntityRegistryView`, `world.entityRegistry()`, and validated `world.loadEntityRegistry(generations, recycled)` with optional `recycled` reconstruction).
- **Key files / specs:** `src/snapshot.zig`, `src/world.zig`, `src/store/sparse_set.zig`, `src/root.zig`, `openspec/specs/world-snapshots/spec.md`, `openspec/specs/component-storage/spec.md`, `openspec/changes/archive/2026-12-10-world-snapshots-and-save-load/`.

### BL-07: Standalone `ecs.join(...)` Multi-Store Iterator Utility
- **Status:** Done (implemented in `src/schedule/join.zig`, exported as `ecs.join`, `ecs.joinExclude`, `ecs.JoinIterator`)
- **Outcome:** Added pure local `ecs.join(.{ ... })` and `ecs.joinExclude(.{ ... }, .{ ... })` iterators accepting `Read`/`Write`/`ReadField`/`WriteField` and `*SparseSet`/`*const SparseSet` with dynamic smallest-driver selection, direct dense indexing on the driver store, ZST support, and zero changes to `World`, `Schedule`, or `ConflictGraph`. Spec updated in `openspec/specs/entity-liveness/spec.md`.

### BL-08: Runtime Per-System Profiling Hooks & System Setup Injection
- **Status:** YAGNI-gated
- **Why:** `Schedule.formatPlan()` provides static DAG inspection, but there is no runtime per-system timing callback/hook for frame-budget profiling, and `Schedule.init(allocator)` only invokes `System.init()` or `System.init(allocator)` (external setup dependencies currently flow through `RunCtx` or `Singleton`).
- **Dogfooding note (Pac-Man):** Existing `1.0.0` diagnostics (`comptime Schedule.formatPlan()`, `RenderSchedule.is_read_only`, and `ecs.log` with `compiled_in`, `setLevel`, `asText`) already covered startup schedule inspection and live `F1`/`F3` debug overlays cleanly; runtime per-system profiling hooks and setup injection were not needed.
- **Key files / specs:** `src/schedule/schedule.zig`, `src/schedule/executor.zig`, `openspec/specs/schedule-runtime/spec.md`.

### BL-11: Strict ST/MT `EntityRef` ID Determinism under Parallel `Commands.spawn()`
- **Status:** Open (design exploration needed; surfaced in Pong ST-vs-MT parity tests)
- **Why:** While `Schedule` flushes `Commands` and merges `EventWriter` buffers in strict system declaration order at stage boundaries, parallel systems in the same stage that both call `cmds.spawn()` race on `World`'s shared lock-free `EntityReserver`. In Pong's `.reactions` stage (`HitFxSystem` ∥ `ScoreAndServeSystem`), every physics value, score, PRNG state, and group size matched bit-for-bit across ST and MT, *except* `MatchState.active_ball.id` (`21` in ST vs `18` in MT).
- **Dogfooding note (Pac-Man):** Not blocking for gameplay — in Pac-Man's `.reactions` stage (concurrent `PopupSpawnerSystem` ∥ `ParticleFxSpawnerSystem` ∥ `AudioCueSystem`), keeping gameplay logic and `GameState.prng` independent of numeric `EntityRef.id` yielded exact ST-vs-MT parity across 600-tick gameplay and simultaneous multi-spawner tests in both Debug and `ReleaseFast`. Confirms `BL-11` is only needed when callers require deterministic numeric entity IDs for raw-ID replays or lockstep sync.
- **Dogfooding note (zecs-net 0.1.0):** Not blocking for client-server replication (`NetId` decouples wire identity from local `EntityRef.id`). Remains low-urgency until multi-threaded deterministic lockstep is needed.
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
- **Dogfooding note (Pac-Man):** Whole-scene GPU cache invalidation (`MazeCache.ensureBaked(grid, tile_px, flash_white)`) was trivial using explicit dirty-key comparison outside `World`, avoiding per-component dirty-tracking overhead.
- **Dogfooding note (zecs-net 0.1.0 → 0.2.0):** Remains YAGNI-gated — a global per-tick dirty flag on `SparseSet(T)` is the wrong primitive for multiplayer delta snapshots because clients have differing `last_acked_snapshot_tick` baselines, `Write(T).valuesMut()` exposes raw `[]T`, and manual `markDirty` calls risk silent desyncs. Baseline snapshot ring + value/epsilon diffing inside `zecs-net` solves per-client deltas cleanly without bloating `SparseSet(T)`.
- **Design constraint:** `Write(T).valuesMut()` returns a raw `[]T` for zero-overhead iteration, so automatic per-element write interception would compromise core slice ergonomics. Candidate `zecs`-native shapes: documented userland ZST `Dirty` tag (`SparseSet(struct {})`), coarse store-level change ticks, or an opt-in dirty-bitset sidecar.
- **Key files / specs:** `src/store/sparse_set.zig`, `src/schedule/access.zig`, `openspec/specs/component-storage/spec.md`, `openspec/specs/system-access/spec.md`.

### BL-17: Multi-Component `World.spawn(.{ ... })` Bundle Sugar
- **Status:** Done (implemented `World.spawn`, `Commands.addBundle`, `Commands.spawnWithBundle` via `src/shared/bundle.zig`)
- **Outcome:** Added `World.spawn(.{ ... })` with strong OOM rollback across both fresh and recycled entity slots, plus additive `Commands.addBundle(ref, .{ ... })` and `Commands.spawnWithBundle(.{ ... })` with pre-reserved OOM atomicity (zero consumed `EntityReserver` IDs on OOM, zero breaking changes to 0-arg `Commands.spawn()`). Supports typed values, runtime anonymous struct literals, defaulted fields, nested structs, and ZST tags. Spec updated in `openspec/specs/world-data-model/spec.md`.

### BL-18: Comptime Access Bundles / Schema-Driven System Views (`ecs.Views(...)`)
- **Status:** YAGNI-gated (Low priority; surfaced in `zecs-net 0.1.0`)
- **Why:** Systems generated from a comptime schema (such as `zecs-net`'s `ClientInterpolateSystem`, generic serializers, or inspector/editor modules) need to access a schema-driven list of `N` component stores, which cannot be expressed as a variable number of Zig `run(...)` parameters and currently forces falling back to an exclusive `world: *World` barrier.
- **Dogfooding note (zecs-net 0.1.0):** `.net_recv` and `.net_send` already want stage/exclusive barriers, and `.interp` using `world_exclusive` is not currently a bottleneck. Adding a general comptime access bundle (expanding a struct of `Read`/`Write`/`ReadSingleton`/`WriteSingleton`/`Entities` descriptors in `ConflictGraph` the same way `Group` already does, without the `FullOwning` prefix constraint) would unlock non-exclusive parallelism for `.interp` and also give large gameplay systems cleaner parameter grouping with zero runtime overhead.
- **Key files / specs:** `src/schedule/access.zig`, `src/schedule/conflict_graph.zig`, `src/schedule/schedule.zig`, `openspec/specs/system-access/spec.md`, `openspec/specs/schedule-runtime/spec.md`.

---

## Priority 3 — Polish & Verification

### BL-09: Add `ReleaseFast` & Formatting Checks to CI / `build.zig`
- **Status:** Done (in `1.0.0` prep)
- **Outcome:** Updated `.github/workflows/ci.yml` with a dedicated `zig fmt --check .` job and a build-mode test/example matrix across `Debug`, `ReleaseSafe`, `ReleaseFast`, and `ReleaseSmall`, plus explicit `-Denable_logging=false` (Debug) and `-Denable_logging=true` (ReleaseFast) runs.

### BL-10: Gameplay-Shaped Example (`DeathSystem` + `Target` + `Commands`)
- **Status:** Done (in `1.0.0` prep)
- **Outcome:** Added `examples/combat.zig` (wired into `zig build example`) demonstrating `ecs.Entities` target dereferencing, `DeathSystem` with `*ecs.Commands(ecs.Empty)`, `LootDropSystem` with subset-typed `*ecs.Commands(LootStores)`, `EventQueue` stage handoff, ABA-safe generation recycling, and `World.clearEntities()`.

### BL-15: `Singleton(T).init` Comptime Reflection Parameter-Type Check
- **Status:** Done (fixed in `src/store/singleton.zig`)
- **Outcome:** Guarded `init`/`deinit` reflection with `@typeInfo(...) == .@"fn"` and `isAllocatorParam` (`?type == std.mem.Allocator`) so default-initializable singletons declaring non-allocator constructors like `init(seed: u64)` fall through cleanly to default field initialization instead of passing `Allocator`. Spec updated in `openspec/specs/component-storage/spec.md`.

### BL-16: `World` Const Group Size & Selective Store Destruction (`groupSize` / `destroyAllInStore`)
- **Status:** Done (implemented in `src/world.zig`)
- **Outcome:** Added `World.groupSize(.group)` accepting `*const World` (with runtime-safe drift check) and `World.destroyAllInStore(.field)` with zero temporary allocation, strong OOM safety, ABA-safe generation bumps, and O(1) `FullOwning` group unpacking. Spec updated in `openspec/specs/world-data-model/spec.md`.
