# Bot sprint W1-C: MCP event routine trigger (B-15)

## Goal

A routine (scheduled task) can subscribe to events that this host's external MCP servers publish
on the `goat://mcp/events` bus. When a matching event arrives, the enabled routine fires once
through the normal scheduler dispatch, with the event shown to the agent as untrusted data. A
routine is created through the WebSocket contract (`ScheduledTaskSchedule`) or the
`schedule.create` / `schedule.update` MCP tools with
`{"type":"mcp_event","server":"github","eventKind":"resources_updated","filter":{...}}`.

## Baseline & Audit Evidence

- Baseline: `origin/goat2` at `441e3b2f40` (2026-12-18).
- Observed (read on the baseline): `crates/goat2-host-mcp/src/mcp/events.rs` already has a bounded,
  redacting, process-wide bus (`global_mcp_event_bus`) with cursor poll and long-poll `wait`, fed
  in-process (`process_supervisor.rs`, `mcp_servers.rs` in goat2-host-mcp-dispatch) and from the
  `lazy-stdio` NDJSON spool. Nothing in the scheduler consumed it.
- Observed: `StoredSchedule::is_webhook()` doubled as "has no timer" in
  `scheduled_tasks/quiet_endings.rs` (failure backoff) and `scheduled_tasks/service.rs` (timing
  edits, resume). A new event-triggered kind must take those paths too, or a failed firing would
  get a timed retry and turn the routine into a timer.
- Observed: the bus rewrites a server name through secret redaction on publish, so long digit runs
  inside a name become `[REDACTED]` (probe: 4 of 2000 random `global-<uuid hex>` names changed).
- Layering: goat2-host-scheduler is layer 6 and goat2-host-mcp layer 5 (already a dependency of
  goat2-host-core), so the scheduler may depend on the bus crate directly.

### Vertical wiring

| Layer | Where | Change |
|---|---|---|
| 1 contracts | `crates/goat2-contracts/src/scheduled_task.rs`, regenerated `packages/contracts-rs` | `ScheduledTaskSchedule::McpEvent { server, eventKind, filter? }`, `ScheduledTaskMcpEventKind`, `ScheduledTaskMcpEventFilter { method?, uriPrefix?, payload? }` |
| 2 ports | `crates/goat2-host-ports/src/scheduled_tasks/` | `StoredSchedule::McpEvent`, `StoredMcpEventKind`, `StoredMcpEventFilter`, validation and normalization, both conversions, `is_mcp_event()` / `is_event_triggered()`, no next run, no catch-up, no timed failure backoff |
| 2 ports (MCP tools) | `crates/goat2-host-ports/src/mcp/schedule.rs`, `core/mcp_ops.rs`, `crates/goat2-host-mcp-catalog/src/catalog/schedule.json` | `mcp_event` trigger kind with `server`, `eventKind`, `filter`, validator, conversion, tool schema |
| 3 scheduler | `crates/goat2-host-scheduler/src/mcp_event_trigger.rs`, `lib.rs` | bus consumer started from `SchedulerDispatch::start_background` |
| 3 host | `goat2-host-core` WebSocket validation, `goat2-host-bot` Hub archive | accept `mcp_event` on create, keep these routines local-only (they listen to this host's MCP servers) |
| 4 clients | `packages/contracts/src/scheduledTask.ts` and its surface mirrors | Effect schema variant so clients decode routines of the new kind |

## Decisions

- **Consumer design (lead).** One task per host reads the bus with a cursor, page by page, so each
  event is matched once and a burst cannot be skipped by a lagging notification. The cursor is
  taken synchronously in `start_with` before the task spawns, so nothing published after the
  scheduler starts is missed.
- **Replay guard (lead).** The spool is re-read from offset 0 when it is attached, which can replay
  old lines with new bus sequence numbers. Events stamped more than 2 s before the consumer
  started never fire.
- **Dedup (lead).** An event fingerprint (server, kind, method, URI, timestamp, payload; never the
  sequence number) is remembered for 10 minutes, at most 1024 at once.
- **Backpressure (lead).** Per routine: no firing while the previous MCP-event firing is being
  admitted or its run is still tracked as active, a 10 s minimum gap, at most 30 firings per
  rolling hour. Skipped events are dropped with a debug log, never queued, so a routine whose own
  run causes MCP events cannot loop. At most 4 admissions run at once and the reader waits for a
  slot, so the backlog stays in the bus's bounded ring (overflow is logged as missed events).
- **Normal dispatch path (lead).** Firings call `dispatch_task_inner(..., automatic = true)`, so
  bound threads, fresh sessions, gate scripts, team routines, Hub admission, notifications and
  run settlement behave as for a timer firing. `is_event_triggered()` keeps the failure backoff
  from giving these routines a timer.
- **Prompt framing (lead).** The event is appended as one JSON line inside
  `<mcp-event-{random nonce}>`, labelled untrusted, with mentions, skill and currency sigils and
  frame-like tags defused (same idea as the webhook template), and the payload replaced by its
  size above 8 KiB.
- **Delegation (lead).** Grok 4.7 (high, default tier) built the `schedule.*` MCP surface, catalog
  and TypeScript schema slice; Kimi 3.1 Pro (high) wrote the whole-Host end-to-end tests. The
  helpers shared the lead's checkout and target folder with disjoint file ownership because the
  4-core VM cannot afford a cold build per worktree. The Kimi helper stopped before compiling on
  the preflight's kache check; the lead ran its tests, fixed two of its waits and ran the load proof.
- **Filter language (lead).** Payload predicates reuse the webhook filter ops and semantics
  (`equals`, `notEquals`, `startsWith`, `in`, `exists`; `[]` expands an array; a missing value
  fails every op but `exists` with `false`). Paths are relative to the event payload. `in` also
  accepts numbers and booleans. The server is required and matched exactly; there is no wildcard.
- **Manual run (lead).** `schedule.run` stays allowed for `mcp_event` routines (prompt without an
  event block), unlike webhooks. `goat2 schedule run` (CLI) queues an immediate run through
  `next_run_at`; `catch_up_grace_ms` gives `mcp_event` the fixed-time window so the ticker
  dispatches that run instead of silently clearing it.
- **Behind a switch for app clients (lead, after C-gate round 1).** The WebSocket
  `list_scheduled_tasks` answer leaves `mcp_event` routines out (`ScheduledTaskService::list_app_tasks`)
  and `packages/contracts` keeps the kind out of the read `ScheduledTaskSchedule` (it is in the
  upsert schema and exported as `ScheduledTaskMcpEventSchedule`). The web, mobile and desktop
  routine screens cannot show the kind, an older client fails to decode a whole list holding an
  unknown kind, and `apps/web` belongs to another lane while an `apps/mobile` change needs a
  Release simulator proof this Linux VM cannot make. Agents create and list these routines through
  MCP `schedule.*`. `client-runtime` also skips the kind and refuses to adapt one as a webhook.
- **Team routines (lead, after C-gate round 1).** A `team-routine:<id>` or inline team routine
  prompt is the routine definition, so the event block is not appended to it.
- **Stale relative to the last firing (lead, after C-gate round 1).** Before admission and again at
  dispatch the routine is re-read; an event stamped before its last firing's `completedAt` (a
  spool line read late) or arriving while its last run is `running` never fires it.
- **Corrupt rows (lead, after C-gate round 1).** The consumer lists routines with
  `ScheduleStore::list_readable_tasks`, which skips an undecodable row instead of failing, so one
  corrupt row cannot stop every event routine.
- **Null predicate values (lead, after C-gate round 1).** `equals` / `notEquals` refuse `null`
  (a stored `null` reads back as no value); `exists` covers it.
- **Ratchets (lead).** `scheduled_tasks/mod.rs` would have crossed 1000 production lines, so the
  `mcp_event` model moved to `scheduled_tasks/mcp_event.rs` and the contract conversions to
  `scheduled_tasks/convert.rs` (both re-exported, no path changes). The host-core line ratchet is
  held by keeping the logic in host-ports (`list_app_tasks`, `mcp_ops::update_trigger`). The
  event framing returns an error instead of `expect` on the constant regex.
- **Catalog size (Grok slice, adjusted by lead).** `schedule.create` must stay under the 4000-byte
  listing cap. The lead restored the tool description, prompt and gate script guidance the slice had
  shortened and compacted only the new payload predicate items on `schedule.create` (3955 bytes);
  `schedule.update` keeps the full predicate schema.
- **Local-only in the Hub archive (lead).** `mcp_event` routines are not exported to the Hub,
  like webhooks and gate scripts.
- **Process (lead).** The `$cxc-loop` skill and `cxc` CLI are not installed on the lane VM; the
  PABCD phases ran by hand and are recorded here. The VM has no kache, so
  `scripts/disk-preflight.sh` exits 1 on the machine check (disk passed: 254 GB free). The lane
  owner confirmed building without kache; incremental stays off and no debug-info settings changed.

## Active Branches/SHAs

| Branch | Owner (lane/thread) | Scope | Tip or landed SHA (date) |
|---|---|---|---|
| `feat/bot-sprint-w1-c-mcp-events` | W1-C | B-15 | see Verification Proofs (2026-12-18) |

## Verification Proofs

Recorded at the end of the lane on the final head (see the PR description for the exact SHA).

## Open Gaps

1. P2: `mcp_event` routines are hidden from the app routine screens (web, mobile, desktop) until a
   UI slice adds the kind; then drop `list_app_tasks`'s filter and add the kind to the read schema.
2. P3: events published between host start and the scheduler's start are not seen (the cursor
   starts at the bus's latest event), by design of the replay guard.
3. P3: the bus redacts digit runs inside server names on publish, so a configured server whose name
   contains a long digit run never matches. Next step: validate or warn on such names at create
   time, or match against the bus's sanitized form.
4. P3: the cooldown, hourly cap and concurrency are constants; no per-routine setting.
