# Design

## Context

See [proposal.md](proposal.md) for the Pong dogfooding findings driving this change.

Three specific implementation bottlenecks were identified in the current `0.3.0` codebase:
1. `src/schedule/schedule.zig` (17 sites) and `src/schedule/access.zig` (2 sites) index `@Tuple` and `std.meta.ArgsTuple` fields via `@field(tuple, std.fmt.comptimePrint("{d}", .{i}))`. In Zig `0.17.0`, each unique `comptimePrint` expands through `std.Io.Writer` (`Placeholder.parse` / `printValue`), consuming hundreds of comptime branches — hitting an un-workaroundable 3000-branch ceiling inside runtime method `Schedule.init` at 5+ stages.
2. `ConflictGraph` calls `validateStageMessage` (running `analyzeSystem` on all `N` systems) and then immediately calls `analyzeSystem` a second time on all `N` systems inside `computed`, doubling comptime branch usage, while zero `@setEvalBranchQuota` calls exist anywhere in `src/`.
3. `World` currently has no bulk entity reset (`clearEntities`) or bulk event-queue reset (`clearEventQueues`), forcing consumers to read `world.next_entity` and manually enumerate every `EventQueue(T)` field during scene/match resets.

## Goals / Non-Goals

**Goals:**
- Eliminate all `std.fmt.comptimePrint` tuple indexing across `schedule.zig` and `access.zig`.
- Remove redundant comptime analysis in `ConflictGraph` and provide scaled internal `@setEvalBranchQuota` budgets so realistic multi-stage / multi-store schedules compile cleanly with zero caller workarounds.
- Provide $O(N + S)$ ABA-safe `world.clearEntities()` and comptime-scanned `world.clearEventQueues()`.
- Document concurrent `Commands.spawn()` ID ordering semantics accurately and update `BACKLOG.md` to track deferred harder topics.

**Non-Goals:**
- Changing `EntityReserver` or `ConflictGraph` to enforce bit-identical `EntityRef.id` values across parallel `Commands.spawn()` calls under `runMultiThreaded` (deferred to backlog for dedicated exploration).
- Adding multi-channel `EventReaderField` / `EventWriterField` views (remains YAGNI in `BL-04`).
- Adding `ecs.join(...)` (validated YAGNI in Pong; remains in `BL-07`).

## Decisions

### 1. Direct tuple indexing + single-pass `ConflictGraph` + scaled `@setEvalBranchQuota`
- **Tuple indexing**: Replace every `@field(t, std.fmt.comptimePrint("{d}", .{i}))` with `t[i]` on `@Tuple(&ts)` and `std.meta.ArgsTuple(...)`. Direct tuple indexing is native Zig syntax with zero comptime branches.
- **Single-pass `ConflictGraph`**: Inline the validation check into `computed` (calling `analyzeSystem` once per system and `@compileError(msg)` on `.err`) instead of running `validateStageMessage` first and re-analyzing every system. Keep `validateStageMessage` exported for diagnostic tests.
- **Scaled internal `@setEvalBranchQuota`**:
  - Inside `ConflictGraph` and `validateStageMessage`: compute a generous budget scaled from `N` (system count) and `M` (store count), e.g. `10_000 + (N + 1) * (N + 1) * (M + 4) * 8 + (N + 1) * (N + 1) * (N + 1) * 4`, before analyzing systems and running transitive closure/reduction.
  - Inside `ConflictGraph.formatPlan()` and `Schedule.formatPlan()`: set a scaled quota (`10_000 + N * (N + 1) * 1000`) because `formatPlan` legitimately uses `std.fmt.comptimePrint`.
  - Inside `Schedule`: set a scaled quota across stages (`10_000 + (num_stages + 1) * (store_names.len + 1) * 500`) before building `graphs`.
  - Inside `World` / `group.validateGroupsMessage`: set a scaled quota (`10_000 + num_stores * num_stores * 16`) for worlds with many stores/groups.
- *Alternative considered*: Leaving `@setEvalBranchQuota` to callers. Rejected because callers cannot raise the quota inside runtime methods like `Schedule.init` and shouldn't need boilerplate wrappers around `ecs.Schedule(...)`.

### 2. `World.clearEntities()` implementation and OOM safety
- Signature: `pub fn clearEntities(self: *Self) std.mem.Allocator.Error!void`.
- Precondition: `std.debug.assert(!self.reservations_active);` (matching `createEntity` and `destroyEntity`).
- Algorithm ($O(N + S)$ where $N = \text{next\_entity}$, $S = \text{stores}$):
  1. Fallible allocation step FIRST: `try self.recycled.ensureTotalCapacity(self.allocator, self.next_entity);`. If this fails with `error.OutOfMemory`, no world state has been mutated.
  2. Infallible store clear: `inline for` all `.entity_store` fields calling `clearRetainingCapacity()` (leaving `.singleton` stores untouched).
  3. Infallible group reset: add `groups.resetAll(&self.stores)` on `GroupState` that zeroes every `sizes[gi] = 0` and calls `recordGroupVersions(&self.stores, gi)` so `hasGroupDrift` stays `false` in runtime-safe builds.
  4. Infallible generation bump & recycle rebuild:
     - Clear `self.recycled.clearRetainingCapacity()`.
     - Walk `id` from `self.next_entity` down to `0` (reverse order):
       - If `(self.generations.items[id] & 1) == 0`, bump `self.generations.items[id] +%= 1` (live even -> dead odd).
       - `self.recycled.appendAssumeCapacity(id);`
     - Rebuilding `recycled` in reverse order (`next_entity - 1` down to `0`) guarantees:
       - No duplicate entries for slots that were already dead/recycled before `clearEntities()`.
       - Already-dead slots keep their existing odd generation without double-bumping.
       - Subsequent `createEntity()` LIFO pops cleanly reissue IDs `0, 1, 2, ...` at bumped even generations (`gen >= 2`).
- *Alternative considered*: Resetting `next_entity = 0` and clearing `generations` / `recycled` (infallible `void`). Rejected because any `EntityRef{ .id = 0, .gen = 0 }` lingering in a `Singleton` (such as `MatchState.active_ball`) would silently alias the next entity created after reset (ABA bug).

### 3. `World.clearEventQueues()` comptime detection
- Add `pub const is_event_queue = true;` marker to `EventQueue(T)` in `src/event/event_queue.zig`.
- Add helper `isEventQueueType(comptime T: type) bool` checking container type + `@hasDecl(T, "is_event_queue") and T.is_event_queue`.
- Add `pub fn clearEventQueues(self: *Self) void` on `World`:
  - `inline for` over `stores_info.field_names, stores_info.field_types`: for every field with `FType.store_kind == StoreKind.singleton` and `isEventQueueType(FType.Elem)`, call `@field(self.stores, fname).getMut().clearRetainingCapacity()`.
- *Alternative considered*: Duck-typing on `clearRetainingCapacity()` across all singletons. Rejected because non-event singletons (e.g., custom `ArrayList`-backed caches or user state) might declare `clearRetainingCapacity()` and must NOT be cleared by `clearEventQueues()`.

## Risks / Trade-offs

- **[Risk] `clearEntities()` O(next_entity) scan & `recycled` capacity**: If a game previously peaked at 1,000,000 entities and calls `clearEntities()`, `recycled` grows to hold `next_entity` IDs (4 MB for `u32`). → Mitigation: `generations` already holds `next_entity` entries (4 MB), so memory scales identically to peak entity count and retains capacity across resets with zero churn; this is standard for generational-handle ECS worlds.
- **[Risk] `@setEvalBranchQuota` formula under-estimates extreme synthetic schedules**: Very large schedules (e.g., 100 systems in a single stage) could still exceed a tight formula. → Mitigation: Use conservative cubic + quadratic terms with a comfortable base (`10_000`) and verify with a 6-stage, 16-store, 12-system Pong-shaped regression test in `src/schedule/schedule.zig`.
