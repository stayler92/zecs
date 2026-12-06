# Tasks

## 1. Comptime Branch-Quota Scalability

- [x] 1.1 Replace all `@field(tuple, std.fmt.comptimePrint("{d}", .{...}))` tuple accesses in `src/schedule/schedule.zig` (17 sites) and `src/schedule/access.zig` (2 sites) with direct tuple indexing (`tuple[i]`), and verify `zig build test` passes.
- [x] 1.2 Eliminate the duplicate `analyzeSystem()` pass in `src/schedule/conflict_graph.zig` and add scaled internal `@setEvalBranchQuota(...)` budgets in `ConflictGraph`, `validateStageMessage`, `formatPlan`, `Schedule`, and `group.validateGroupsMessage`, verified by a regression test in `src/schedule/schedule.zig` declaring a 6-stage, 16-store, 12-system schedule (including `FullOwning` groups, `Singleton`, `EventQueue`, `Commands`, `Entities`, and `formatPlan()`) with zero caller `@setEvalBranchQuota` workarounds.

## 2. World Bulk Reset Helpers (`clearEntities` & `clearEventQueues`)

- [x] 2.1 Add `GroupState.resetAll(&self.stores)` in `src/group/group.zig` and `World.clearEntities()` in `src/world.zig` (OOM-safe `recycled` preallocation, capacity-retaining `.entity_store` clears, group resets with synced structural versions, even-to-odd generation bumps without double-bumping already-dead slots, preserving all singletons), and verify unit tests covering live + already-dead entities, ABA stale-ref rejection, `FullOwning` drift absence, singleton preservation, empty/repeated calls, and OOM rollback.
- [x] 2.2 Add `pub const is_event_queue = true;` to `EventQueue(T)` in `src/event/event_queue.zig` and `World.clearEventQueues()` in `src/world.zig` (clearing all `Singleton(EventQueue(T))` stores retaining capacity while leaving non-event singletons and entity stores untouched), and verify unit tests covering multi-queue worlds, non-event singletons with a `clearRetainingCapacity` method, and worlds with zero event queues.

## 3. Documentation & Backlog Sync

- [x] 3.1 Document concurrent `Commands.spawn()` ID arrival-order semantics alongside deterministic declaration-order flush/merge guarantees in `src/schedule/schedule.zig`, `src/entity/reserver.zig`, and `README.md`, and note `clearEntities()` / `clearEventQueues()` in `README.md`; verify doc comments and README are accurate and formatted.
- [x] 3.2 Update `BACKLOG.md` to record `BL-02` (Pong dogfooding) and `BL-03` (`World.clearEntities()`) as done, narrow `BL-04` to multi-channel event fields (`EventReaderField`/`EventWriterField`), note `BL-07` (`ecs.join`) as YAGNI-validated, and add a new backlog item for exploring strict ST/MT `EntityRef` ID determinism under parallel `Commands.spawn()`.

## 4. Full Verification

- [x] 4.1 Run `zig fmt --check .`, `zig build test`, `zig build test -Doptimize=ReleaseFast`, and `zig build example`, confirming all pass with zero warnings or leaks.

## Workflow follow-up

- Review the completed change and archive `pong-feedback-fixes` via `/openspec-archive-change` when ready.
