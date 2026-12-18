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
- **Filter language (lead).** Payload predicates reuse the webhook filter ops and semantics
  (`equals`, `notEquals`, `startsWith`, `in`, `exists`; `[]` expands an array; a missing value
  fails every op but `exists` with `false`). Paths are relative to the event payload. `in` also
  accepts numbers and booleans. The server is required and matched exactly; there is no wildcard.
- **Manual run (lead).** `schedule.run` stays allowed for `mcp_event` routines (prompt without an
  event block), unlike webhooks.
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

1. P3: the bus redacts digit runs inside server names on publish, so a configured server whose name
   contains a long digit run never matches. Next step: validate or warn on such names at create
   time, or match against the bus's sanitized form.
2. P3: `apps/web` (owned by another lane) does not show or edit `mcp_event` routines yet; its
   `parseSchedule` drops unknown kinds. Next step: a web slice for the routine editor.
3. P3: the cooldown, hourly cap and concurrency are constants; no per-routine setting.
