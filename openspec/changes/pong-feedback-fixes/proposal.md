# Proposal

## Why

Dogfooding `zecs 0.3.0` in a playable ANSI terminal Pong game surfaced two immediate usability blockers and two low-risk scene-reset gaps: multi-stage schedules hit Zig comptime eval-branch quota failures (including an un-workaroundable 3000-branch ceiling in `Schedule.init` at 5+ stages), scene/match resets had to reach into `world.next_entity` and manually enumerate every `EventQueue(T)` singleton, and parallel `Commands.spawn()` ID ordering semantics were undocumented. Fixing the clear-cut items now unblocks real multi-stage consumers while logging the harder design explorations (such as strict multi-threaded `EntityRef` ID determinism) in `BACKLOG.md` for dedicated follow-up.

## What Changes

- **Eliminate comptime branch-quota failures in `Schedule`, `ConflictGraph`, and `Group`**:
  - Replace all `@field(tuple, std.fmt.comptimePrint("{d}", .{i}))` tuple accesses in `src/schedule/schedule.zig` and `src/schedule/access.zig` with direct zero-branch tuple indexing (`tuple[i]`).
  - Remove the duplicate `analyzeSystem()` pass in `ConflictGraph`.
  - Apply internal scaled `@setEvalBranchQuota(...)` inside `Schedule`, `ConflictGraph`, `validateStageMessage`, `formatPlan`, and `World` validation so multi-stage / multi-store schedules compile without caller workarounds.
- **Add `World.clearEntities()` (`BL-03`)**:
  - Destroys all live entities in $O(N + S)$ time by clearing all `.entity_store` stores retaining capacity, resetting all `FullOwning` group sizes to `0` with synchronized structural versions (zero drift), transitioning live even generations to odd, and recycling dead slots into `recycled` while leaving all `Singleton` stores intact.
- **Add `World.clearEventQueues()` (clearing slice of `BL-04`)**:
  - Marks `EventQueue(T)` with `pub const is_event_queue = true` and adds a comptime-scanned `world.clearEventQueues()` helper that calls `clearRetainingCapacity()` on every `Singleton(EventQueue(T))` field on `World` without touching other singletons or entity stores.
- **Document parallel `Commands.spawn()` ID ordering semantics**:
  - Explicitly clarify in specs, doc comments, and `README.md` that inter-stage command flush order and event merge order are strictly declaration-ordered, whereas `EntityRef` IDs reserved concurrently via `Commands.spawn()` across parallel systems depend on thread arrival order.
- **Sync `BACKLOG.md`**:
  - Mark `BL-02` (Dogfooding) and `BL-03` (`World.clearEntities()`) done, record `BL-07` (`ecs.join`) as YAGNI-validated, narrow `BL-04` to remaining multi-channel event fields (`EventReaderField` / `EventWriterField`), and add a new backlog item for exploring strict ST/MT `EntityRef` ID determinism under parallel `Commands.spawn()`.

## Capabilities

### New Capabilities
- *(none)*

### Modified Capabilities
- `schedule-runtime`: Require multi-stage / multi-store `Schedule` instantiation, `Schedule.init`, `ConflictGraph`, and `formatPlan()` to compile without consumer `@setEvalBranchQuota` workarounds; clarify that deterministic inter-stage sync points guarantee declaration-order command flush and event merge while concurrent `Commands.spawn()` IDs reflect thread arrival order.
- `world-data-model`: Add `World.clearEntities()` for capacity-retaining entity and group reset (preserving singletons) and `World.clearEventQueues()` for clearing all `Singleton(EventQueue(T))` stores retaining capacity.
- `entity-liveness`: Specify that `World.clearEntities()` preserves the even/odd generational liveness invariant by transitioning live even generations to odd and recycling slots so lingering `EntityRef`s in singletons or external state are never silently aliased.

## Impact

- Affected code: `src/schedule/schedule.zig`, `src/schedule/access.zig`, `src/schedule/conflict_graph.zig`, `src/event/event_queue.zig`, `src/group/group.zig`, `src/world.zig`.
- Affected docs/tracking: `README.md`, `BACKLOG.md`.
- No breaking API changes; strictly additive on `World` and `EventQueue` plus internal comptime quota/indexing improvements.
