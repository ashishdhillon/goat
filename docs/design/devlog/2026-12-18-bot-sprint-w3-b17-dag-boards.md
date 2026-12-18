# 2026-12-18 Bot Sprint W3-B17: Thread Boards G2-10..G2-12 residual + workflow DAG editor with a v2 approval step

Lane W3-B17 of the GOAT 2 Bot Gap Closure Sprint. Branch `feat/bot-sprint-w3-b17-dag-boards`, based on
`origin/goat2` `5ff904673e` (contains B-10 #6354 and PHIL-01..07).

## Loop

The lane runs Plan, Audit, Build, Check, Done by hand: the coordinating session's working folder is not
the repository, so the loop tool could not bind this worktree as its source and its goalplan stays
unbound. Phases, proofs and open items are recorded here instead.

## Part B: `goat-team-routine/v2` and the approval step

### Forward safety (older hosts never run a v2 routine as a prompt)

- `crates/goat2-host-scheduler/src/team_routines.rs`: `TeamRoutineSpec` and `TeamRoutineStep` refuse
  unknown fields, so a v1 reader refuses a step with `kind: "approval"`. `resolve_team_routine_from_prompt`
  refuses every `goat-team-routine/*` header other than `goat-team-routine/v1\\n`, and a
  `team-routine:v2/<id>` prompt that reached the v1 path, instead of returning `Ok(None)` (which sent
  the text to a bot as a plain prompt).
- v2 definitions live in `<dataDir>/team-routines-v2/<id>.v2.json`, a folder no older host reads; every
  v2 struct refuses unknown fields and must carry `format: "goat-team-routine/v2"`.
- A v2 schedule stores its routine in the new `scheduled_tasks.team_routine_v2_ref` column. Its legacy
  `prompt` is `team-routine:v2/<id>`: an older host reads that as a v1 reference whose id (with `/`) it
  refuses, so it fails closed. `normalize_team_routine_v2_ref` pins the prompt to the reference on create
  and update. Raw v2 JSON never goes into `scheduled_tasks.prompt`.
- `save_team_routine` writes v1 JSON when a routine has no approval step and v2 only when it has one.
  `HostStatus.teamRoutinesV2` advertises the frames.
- v2 schedules are local-only in a Hub move (`auto_hub/archive/routines.rs` `local_only`), like gate
  scripts: the definition and its run records stay on the computer that holds them.

### The approval step

- `TeamRoutineStepV2::Approval` (`team_routines_v2/spec.rs`): a question, dependencies, a wait of
  60 s to 7 days (24 h by default) and `onFailure` `abort` or `skip_dependents`; `continue` does not
  exist for it and is refused when an editor definition asks for it. It takes no bot or gate.
- Every approval is `wfapr_<runId>_<stepId>` (`goat2_contracts::workflow_approval_id`). Only
  `decide_team_routine_approval` (desktop only in `phone_policy.rs`) answers it. Refused elsewhere with
  `goat2_contracts::is_workflow_approval_id`: MCP `decision.answer` (`goat2-host-mcp` handlers),
  `resolve_request` (`execute_4_5.rs`), and standing grants (`StandingGrantStore::add_grant` and
  `matches_standing_grant`). The chat "yes" shortcut and automatic review of B-12 have not landed on
  `goat2`; they must call the same predicate when they do.
- Descendants of an approval start only with a positive receipt that names the approval request, the run's
  definition snapshot SHA-256 and the step, decided before expiry (`engine.rs` `approval_granted`). A
  rejected, expired or unmatched approval skips every descendant whatever their failure policy says.

### Durable runs

- `team_routines_v2/run_store.rs`: one `<dataDir>/team-routine-runs/<runId>.json` per run, written with
  `durable_fs::write_file_atomic`, every change a compare-and-swap under the run's own lock that raises
  `revision` by one. The record holds run, firing, routine and schedule ids, definition version, the
  definition snapshot and its SHA-256, the caller's runtime ceiling, the run nonce, per-step status
  (`pending | gate_running | running | waiting_approval | succeeded | gate_skipped | dependency_skipped |
  approval_rejected | approval_expired | failed`), redacted gate output, the rendered prompt and the reply
  (each at most 16 KiB, redacted) and the approval receipts.
- `executor.rs`: a gate is committed as `gate_running` before it runs; a restart in that state fails the
  step (or the run, for the routine gate) as `gate_script_outcome_uncertain` and never runs it again. The
  target thread is recorded before a step's input is sent; after a restart a `running` step whose input
  that thread already admitted fails as `step_outcome_uncertain_after_restart`, one whose input never
  arrived starts again. Waiting approvals keep waiting and an expiry timer settles them.
- Actor-side dedup (`core/actor/handle.rs`): a system input whose client request id starts with
  `TEAM_STEP_PREFIX` (`team:`) is answered with the earlier admission when the thread's log already has
  it, in the actor, serialized with acceptance.
- `decide_team_routine_approval` (`engine.rs` `apply_decision`): the client request id's receipt first
  (same answer replays, another answer is `idempotency_conflict`), then `expectedRevision`, then the
  approval itself and its expiry, then one commit with `revision + 1`.

### Trash, redaction, UI

- `delete_team_routine` moves the definition into `<dataDir>/team-routines-trash/<receiptId>/` for 7 days
  (refused while a schedule runs it unless `force`) and cancels its waiting runs; deleting a schedule
  cancels that schedule's waiting runs (the scheduler port's `purge_wakes`). `restore_team_routine` is a
  conflict when a routine with that id exists again.
- `TeamRoutineRunSummaryView` carries ids, statuses, short redacted reasons and the approval question; no
  gate script, prompt body, local path or output (`the_run_view_carries_no_prompt_gate_or_output`). The
  phone may list runs (`orchestration:read`); every other v2 frame is desktop only.

## Part A: thread boards

### G2-10: one membership lock and a pure join policy (L4)

- `crates/goat2-host-ports/src/board/membership.rs`: the host-wide membership lock
  (`lock_membership`, an owned `MembershipGuard` passed into guarded store calls, so nested locking
  cannot happen) and the pure `evaluate_board_join_policy` over `BoardJoinPolicyInput`. Before, the lock
  lived in `goat2-host-mcp-dispatch` and covered only local MCP; peer join, leave and implicit enrolment
  and the person's WebSocket join did not take it, the peer receiver discarded enrolment errors, and
  `enrol_remote_child` could create a board before the call failed.
- Local MCP (`extra_dispatch/board/{access,mod}.rs`), peer `board_call` (`board_rpc.rs` and
  `HostBoardRuntime::prepare_remote_call`) and WebSocket board actions all take the lock and the policy
  before any board creation (#6220).
- The receiver binds the Pen-proved asker, the remote thread and the board owner
  (`goat2_host_peer::rpc::board_dispatch`); direct-child and runtime-ceiling rules apply, and a missing
  owner or ceiling refuses membership changes. Dispatch records now carry `caller_runtime_ceiling`
  (strictest kept across re-records, `cross_thread::merge_dispatch_ceiling`); a legacy record without one
  still serves an existing member's reads and posts, while join, enrol and leave fail closed.

### G2-11: Hub move rebind of remote-board wake authority

- `crates/goat2-host-peer/src/rebind.rs`: `RebindOriginNotice` (cluster scope, old and new Hub node and
  epoch, child thread, correlation, old and new origin thread) with a SHA-256 `digest` of its canonical
  tuple. The child accepts it only from the Pen-proved node its binding names, which must also be the
  notice's old Hub, for a live binding with the same correlation and origin, at an epoch strictly newer
  than `binding.scope_epoch` (new field, default 0). The rebound ledger is saved before the answer
  (`serve`); a failed save restores the old binding and answers retryable. After the rebind the existing
  `launched_by` check refuses the old Hub's push wakes. `RebindOutbox`
  (`<dataDir>/remote-rebind-outbox.json`, atomic writes, at most 4096 notices, backoff 5 s to 15 min)
  keeps notices for offline children across restarts.
- Boards archive v2 (`auto_hub/archive/boards.rs`) carries the moved conversations' remote dispatch
  records, also when no board journal exists yet; v2 is written only then. Staging refuses a record whose
  correlation is already used by another dispatch, before the move commits; the same dispatch coming back
  (a Hub moving back) is replaced by the carried record under its current name. The install fails when the
  ledger cannot be saved.
- `auto_hub/rebind.rs` works from committed state and exact evidence: every copy this machine exports
  while it owns the Hub records which dispatch records it carries under the digest a move publishes, and
  the machine records the generation it owns (`<dataDir>/hub-rebind-state.json`, one lock for every
  read-modify-write). When the control state shows the next generation committed and installed elsewhere,
  the publication digest names the copy that moved; the machine queues one notice per record that copy
  carried, naming the origin exactly as the destination renamed it
  (`local("thr", hash("publish-<operation>-<digest>"), old)`). A notice is sent only while that exact
  operation is the installed publication. An adoption of the destination's own seal carries none of this
  machine's records, so it sends nothing.
- The new Hub keeps a wake to a child that has not been rebound yet waiting (24 h) without spending its
  send attempts (`BoardWakeOutbox::defer`); a delivered wake clears it.
- Deviations from the approved wording, recorded for review: the notice is authenticated by the Pen
  channel identity plus its digest, not a signature (no portable signing key exists between peers, so only
  the old Hub may send it); capability negotiation is by content (a v1-only destination refuses a v2
  archive and the move fails closed) instead of an explicit exchange; the epochs travel in the notice, not
  in the archive.
- Known limitation (liveness, not safety): a child whose old Hub was offline across two consecutive moves,
  or whose notice was superseded before it was delivered, stays bound to the old machine and takes no
  wakes from later Hubs; the move does not yet report this per child.

### G2-12: child offline Hub in Fleet status

- `apps/web/src/fleet/{FleetHubStatusNotice.tsx,fleetHubStatus.ts}`: the existing `hub_unreachable` and
  `hub_too_old` reasons (generated `FleetHostErrorReason`, no new enum) show one quiet line with Check
  again and the diagnostic behind Details, and "Hub offline" / "Update Hub" on this machine's row only.

## Part B UI: visual DAG editor

- `TeamRoutinesPanel.tsx` (888 to 258 lines) split into `apps/web/src/settings/routines/dag/`
  (`DagCanvas`, `DagInspector`, `TeamRoutineBuilder`, `TeamRoutineCard`, `TeamRoutineRunsDrawer`,
  `teamRoutineSave`, `teamRoutinesV2Client`, each under 500 lines): HTML step cards in topological
  layers with monochrome SVG edges, arrow-key navigation, an ordered stage list below 640 px, an inspector
  for bot and approval steps, v1 save when there is no approval and `save_team_routine` plus
  `teamRoutineV2Ref` otherwise, a runs drawer whose optimistic "Deciding..." never unlocks downstream
  steps before the host's `revision + 1` and rolls back on a conflict, and a 7-day Undo toast. Gated on
  `HostStatus.teamRoutinesV2` through the client capability feed. All nine locales.

## Review

Astra 6.3 (high, default tier), one conversation continued across rounds:

- Astra 6.3 round 1 on Part B: FAIL with 7 P1. Fixed in `ad7260806f`: one run per firing and no schedule
  gate on v2 schedules; a gated step whose input never arrived fails closed after a restart; definition,
  SHA-256 and version re-checked before every settle, answer and recovery; fixed public reason phrases and
  path scrubbing in questions; sticky cancel for any unfinished run plus a schedule-existence check on every
  drive and answer (covers deletion paths that skip the scheduler hook); inline headers other than v1
  refused on create and update; regenerated contracts.
- Fix forward (P2): nested `StoredSchedule` fields are not closed against unknown keys; the v1 last-run
  record shows a run that waits for a person as completed (the runs list shows its true state).
- Not done: a 7-day tombstone and undo for deleting a schedule instance (deleting a schedule cancels its
  waiting runs; definitions have the 7-day trash). GOAT 1 hard-deletes schedules as well.
- Rounds 2 and 3 (G2-11 and the DAG UI): FAIL with 7 and 5 P1. Fixed: notices built from the name the
  destination actually installs, sent only while that exact operation is the installed publication,
  queued from durable export evidence of the exact records the published copy carried, remote-only
  archives carried, collisions refused at staging before Commit, rebind state changes serialized, wakes
  to a child awaiting rebind deferred without spending send attempts, the real v2 `sourceFile` path
  accepted, definition delete with `force: false` and an explicit second confirmation, and a
  schedule-only retry after the definition was saved.
- Round 4: FAIL with 3 P1. Fixed in this commit:
  - A team routine schedule create (`teamRoutineV2Ref`, or a `goat-team-routine/` or `team-routine:`
    prompt) is now a reserved durable receipt (`command_receipts::is_team_routine_schedule_create`). A
    retry with the same `clientRequestId` replays the first answer after a lost answer or a Host
    restart. A Host that stopped mid-create answers an unknown outcome. The same key with other
    arguments is refused. The web no longer guesses a schedule from the list by prompt or reference,
    and a bot-only routine's failed schedule create is retried with the same key.
  - Carried dispatch records go through `PersistedState::record_dispatch`, so a return move keeps the
    stricter ceiling (or no ceiling evidence) and the unwatch already recorded here.
  - Phone and temporary web clients get `[question available on desktop]` for every approval question
    in `team_routine_runs` and `team_routine_run`. The desktop keeps the scrubbed question.
  - The desktop scrub now also replaces `file://` URIs, UNC paths, a path containing `=` and quoted
    paths with spaces. A path may begin after the first `key=` or `key:`. Web addresses stay readable.
  - P2 also fixed: an explicit remote `board.join` checks the owner and child partitions before the
    board is created, so a refused join leaves no board behind.
- Open after round 4 (P2, liveness): per-child degraded status and repair for a missed or superseded
  rebind (see the G2-11 known limitation). Nested `StoredSchedule` unknown fields and the v1 last-run
  view of a waiting run remain as recorded above.
- Round 5: FAIL with 1 P1. A card's Activate schedule sent a new request key each time, so after a lost
  answer a second click, or a click beside the builder's retry, could create a second schedule. Fixed:
  `dag/scheduleActivations.ts` keeps one unconfirmed request (key and payload) per routine
  (`v1:<id>`, `v2:<id>`, `inline:<id>`), shared by the builder and every card, dropped only after the
  host confirmed or definitively refused it. The saved-definition notice now says the schedule is not
  confirmed yet. P2 also fixed: every schedule create looks up an existing receipt (a plain create can no
  longer reuse a team routine schedule's key), and a definite refusal leaves the draft editable with a new
  key for the corrected save.
- Ratchets: `host-core-src-lines` was already over its ceiling upstream (91,638 / 91,495 at the merge
  base). The lane's own addition is about 7 production lines after moving the dispatch ceiling merge,
  the `wfapr_` refusal and the receipt classification into `goat2-host-ports`. No production Rust file
  of the lane crosses 1,000 lines.
- Round 6: FAIL with 2 P1, both about that shared request. It sent an earlier draft's content when the
  routine was saved again with other content (including a draft that never left an offline client), and
  it lived in the panel, so switching tabs dropped it. Fixed in `dag/scheduleActivations.ts`: a request
  is kept only when it reached a host and its outcome is unknown (`notSent` marks a create the adapter
  never sent). The same content resends that exact request. Other content first resends the earlier request
  so its receipt settles it: if it had applied, nothing new is sent and the person is told to remove the
  earlier schedule; if it is still unknown, nothing new is sent; if it was refused, the new content goes
  out with a new key. Each Retry schedule button is bound to its own request. The requests are kept per host
  connection (`scheduleActivationsFor(hostClient)`), so they survive switching tabs. A full page reload
  still drops them; the reloaded schedule list then shows a schedule that was created.
- Round 7: FAIL with 2 P1. A request was recorded only after its answer, so a second Activate while the
  first was in flight sent a second key, and resending an earlier request to settle it could apply the
  earlier content when that request had never reached the host. Fixed: a request is recorded before it
  is sent; the same content joins it while in flight; other content waits for it, and while an earlier
  request with other content stays unconfirmed nothing is sent at all. The builder and the card then
  offer Forget earlier request, for the person to use after checking the routine's schedules. The
  locale catalogs were put back in canonical order (`check-web-i18n.ts --fix-layout`).
- Round 8: FAIL with 1 P1. Forget earlier request asked the person to check a schedule list that can be
  stale, so two schedules could still be made. Rounds 4 to 8 kept patching the client around one gap: it
  cannot know the host's state. Closed on the host instead: a create from a person's client
  (`ScheduledTaskService::create_task_once_per_routine`, used by the WebSocket `create_scheduled_task`)
  refuses a second schedule for the same team routine under the store lock (`invalid_request`, the
  routine known by `edit::team_routine_identity`: `v2:<id>`, `v1:<id>` or the `inline:<id>` an inline
  definition declares). Agent and internal creates keep the general rule, since several schedules may run
  one routine (an existing scheduler test relies on it). The web Forget flow is gone: other content is a
  new request that the host refuses if the routine already has a schedule; the same content waits for a
  request in flight and resends it with the same key through the caller's own create, so every open view
  learns the outcome; a create that throws keeps its request and leaves the in-flight state.
- Round 9: FAIL with 1 P1. The inline TOML id was read by splitting lines, so a quoted `"id"` key or a
  trailing comment slipped past the rule. Fixed: the id is read with the same JSON and TOML parsers the
  scheduler uses (`toml` added to `goat2-host-ports`), and a person's inline definition whose id cannot
  be read is refused. P2 also fixed: a person's edit (`update_task_checked_once_per_routine`) that makes a
  task run another team routine is refused when that routine already has a schedule (unchanged rows are
  left alone), and the check reads only the id, prompt and v2 columns (`list_task_routines`), so a row
  whose other columns cannot be decoded does not block it.
- The lane ran plan, build, check and review by hand. The cxc loop could not bind to this worktree
  because the session started outside it.

## Verification

Red-to-green proofs:
- v1 unknown fields and unknown routine headers: with the two fixes reverted, 2 of 20 v2 tests fail; with
  them, 20 of 20 pass.
- Actor-side `team:` dedup: without the fix the resent step input is admitted twice (two input ids); with
  it, once.
- Round 4, each with only the fix reverted: the Host restart test made a second schedule
  (`sched_ea1f...` and `sched_d7e5...`), the carried-record test stored `FullAccess` over the local
  `ApprovalRequired`, the phone strip test still carried `private.txt`, and 4 web tests failed
  (list guessing, missing same-key retry for bot-only routines, missing `definitionSaved`). All pass
  with the fixes.
- Delegate slices recorded their own red-first runs (G2-10 ceiling direction, G2-12 2 failing then
  passing, DAG save/decide/undo tests failing before the modules existed).

See the lane report for the final command list and results on the pushed head.
