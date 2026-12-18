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

(see the sections below as each slice lands)

## Proofs

See "Verification" at the end.
