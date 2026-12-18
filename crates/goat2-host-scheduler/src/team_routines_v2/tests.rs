//! Tests of `goat-team-routine/v2` (B-17): parsing, the run state machine, approval answers,
//! the durable store, recovery and the trash.

use goat2_contracts::{
    RuntimeMode, TeamRoutineApprovalDecision as D, TeamRoutineDefinitionInput,
    TeamRoutineRunStatus as R, TeamRoutineRunStepStatus as S, TeamRoutineStepFailurePolicy as P,
    TeamRoutineStepInput, TeamRoutineStepKind as K, workflow_approval_id,
};
use goat2_host_ports::scheduled_tasks::ScheduleError;

use super::engine::{self, DecideRequest, StartBot};
use super::run_store::{Commit, RoutineGate, RunRecord, RunStore, fresh_run_id, new_run};
use super::spec::{self, SavedDefinition, TeamRoutineSpecV2};
use super::*;

const NOW: i64 = 1_766_000_000_000;

fn step(id: &str, kind: K, deps: &[&str], on_failure: P) -> TeamRoutineStepInput {
    TeamRoutineStepInput {
        id: id.into(),
        kind,
        bot_id: None,
        prompt: format!("do {id}"),
        depends_on: deps.iter().map(|d| (*d).to_owned()).collect(),
        gate_script: None,
        gate_timeout_ms: None,
        on_failure,
        timeout_ms: None,
        approval_timeout_ms: None,
    }
}

fn input(steps: Vec<TeamRoutineStepInput>) -> TeamRoutineDefinitionInput {
    TeamRoutineDefinitionInput {
        id: "release".into(),
        name: "Release".into(),
        enabled: true,
        schedule: goat2_contracts::ScheduledTaskSchedule::Interval {
            every_ms: 3_600_000,
        },
        gate_script: None,
        gate_timeout_ms: None,
        max_parallel_steps: 2,
        steps,
    }
}

fn v2(steps: Vec<TeamRoutineStepInput>) -> TeamRoutineSpecV2 {
    match spec::definition_from_input(input(steps)).expect("valid definition") {
        SavedDefinition::V2(spec) => spec,
        SavedDefinition::V1(_) => panic!("expected v2"),
    }
}

/// build -> approve -> publish, plus an independent `notes` branch.
fn release_spec(approval_policy: P) -> TeamRoutineSpecV2 {
    v2(vec![
        step("build", K::Bot, &[], P::Abort),
        step("approve", K::Approval, &["build"], approval_policy),
        step("publish", K::Bot, &["approve"], P::Continue),
        step("notes", K::Bot, &[], P::Abort),
    ])
}

fn run_of(spec: TeamRoutineSpecV2) -> RunRecord {
    new_run(
        fresh_run_id(),
        "sched:1",
        "task-1",
        spec,
        RuntimeMode::FullAccess,
        std::path::Path::new("/work"),
        NOW,
        None,
    )
    .expect("new run")
}

fn status(run: &RunRecord, id: &str) -> S {
    run.step(id).expect("step").status
}

fn finish(run: &mut RunRecord, id: &str, to: S) {
    run.step_mut(id).expect("step").status = to;
}

fn decide(run: &RunRecord, id: &str, decision: D, crid: &str) -> DecideRequest {
    DecideRequest {
        client_request_id: crid.into(),
        run_id: run.run_id.clone(),
        step_id: id.into(),
        approval_request_id: workflow_approval_id(&run.run_id, id),
        decision,
        expected_revision: run.revision,
    }
}

// ---- parsing and forward safety ----

#[test]
fn v1_parser_refuses_a_v2_approval_step_instead_of_running_it_as_a_prompt() {
    let raw = r#"{"id":"r","name":"R","schedule":{"type":"interval","everyMs":600000},
        "steps":[{"id":"a","kind":"approval","prompt":"Ship?"}]}"#;
    assert!(crate::team_routines::parse_team_routine_str(raw).is_err());
    let toml = "id = \"r\"\nname = \"R\"\nextra = 1\nschedule = { type = \"interval\", everyMs = 600000 }\n[[steps]]\nid = \"a\"\nprompt = \"p\"\n";
    assert!(crate::team_routines::parse_team_routine_str(toml).is_err());
}

#[test]
fn an_unknown_routine_format_prefix_fails_closed() {
    let dir = tempfile::tempdir().expect("tempdir");
    for prompt in [
        "goat-team-routine/v2\n{\"id\":\"x\"}",
        "goat-team-routine/v9\nanything",
        "goat-team-routine/v1 {}",
        "team-routine:v2/release",
    ] {
        let resolved = crate::team_routines::resolve_team_routine_from_prompt(dir.path(), prompt);
        assert!(
            matches!(resolved, Err(ScheduleError::InvalidRequest(_))),
            "{prompt:?} must be refused, got {resolved:?}"
        );
    }
    let plain =
        crate::team_routines::resolve_team_routine_from_prompt(dir.path(), "summarize the day");
    assert!(matches!(plain, Ok(None)));
}

#[test]
fn a_definition_without_approval_is_saved_as_v1_and_with_one_as_v2() {
    let plain = spec::definition_from_input(input(vec![step("a", K::Bot, &[], P::Abort)]));
    assert!(matches!(plain, Ok(SavedDefinition::V1(_))));
    let gated = spec::definition_from_input(input(vec![
        step("a", K::Approval, &[], P::Abort),
        step("b", K::Bot, &["a"], P::Abort),
    ]));
    assert!(matches!(gated, Ok(SavedDefinition::V2(_))));
}

#[test]
fn an_approval_step_refuses_continue_bots_gates_and_bad_timeouts() {
    let cont = spec::definition_from_input(input(vec![step("a", K::Approval, &[], P::Continue)]));
    assert!(
        cont.is_err(),
        "continue after a refused approval is not allowed"
    );
    let mut gated = step("a", K::Approval, &[], P::Abort);
    gated.gate_script = Some("true".into());
    assert!(spec::definition_from_input(input(vec![gated])).is_err());
    let mut botted = step("a", K::Approval, &[], P::Abort);
    botted.bot_id = Some("ops".into());
    assert!(spec::definition_from_input(input(vec![botted])).is_err());
    for ms in [59_999, 604_800_001] {
        let mut s = step("a", K::Approval, &[], P::Abort);
        s.approval_timeout_ms = Some(ms);
        assert!(spec::definition_from_input(input(vec![s])).is_err(), "{ms}");
    }
    let mut ok = step("a", K::Approval, &[], P::SkipDependents);
    ok.approval_timeout_ms = Some(60_000);
    assert!(spec::definition_from_input(input(vec![ok])).is_ok());
}

#[test]
fn v2_files_refuse_unknown_fields_and_a_missing_approval() {
    let spec = release_spec(P::Abort);
    let mut json: serde_json::Value = serde_json::to_value(&spec).expect("encode");
    assert!(spec::parse_team_routine_v2_str(&json.to_string()).is_ok());
    json["steps"][1]["autoApprove"] = true.into();
    assert!(spec::parse_team_routine_v2_str(&json.to_string()).is_err());
    let mut json: serde_json::Value = serde_json::to_value(&spec).expect("encode");
    json["steps"][1]["onFailure"] = "continue".into();
    assert!(spec::parse_team_routine_v2_str(&json.to_string()).is_err());
    let bots_only = r#"{"format":"goat-team-routine/v2","id":"r","name":"R",
        "schedule":{"type":"interval","everyMs":600000},"steps":[{"kind":"bot","id":"a","prompt":"p"}]}"#;
    assert!(spec::parse_team_routine_v2_str(bots_only).is_err());
}

// ---- the state machine ----

#[test]
fn an_approval_waits_with_its_wfapr_id_and_holds_every_descendant() {
    let mut run = run_of(release_spec(P::Abort));
    let (starts, changed) = engine::settle(&mut run, NOW);
    assert!(changed);
    assert_eq!(
        starts,
        vec![StartBot("build".into()), StartBot("notes".into())]
    );
    finish(&mut run, "build", S::Succeeded);
    finish(&mut run, "notes", S::Succeeded);
    let (starts, _) = engine::settle(&mut run, NOW);
    assert!(starts.is_empty());
    assert_eq!(status(&run, "approve"), S::WaitingApproval);
    assert_eq!(status(&run, "publish"), S::Pending);
    assert_eq!(run.status, R::WaitingApproval);
    let approval = run
        .step("approve")
        .and_then(|s| s.approval.clone())
        .expect("approval");
    assert_eq!(
        approval.approval_request_id,
        format!("wfapr_{}_approve", run.run_id)
    );
    assert_eq!(approval.expires_at_ms, NOW + 86_400_000);
}

#[test]
fn only_an_approved_matching_receipt_releases_the_descendants() {
    let mut run = run_of(release_spec(P::Abort));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    finish(&mut run, "notes", S::Succeeded);
    engine::settle(&mut run, NOW);
    let request = decide(&run, "approve", D::Approved, "c1");
    assert!(matches!(
        engine::apply_decision(&mut run, &request, NOW + 1),
        Ok(Commit::Write(()))
    ));
    run.revision += 1;
    let (starts, _) = engine::settle(&mut run, NOW + 2);
    assert_eq!(starts, vec![StartBot("publish".into())]);
}

#[test]
fn a_tampered_receipt_is_a_hard_barrier() {
    let mut run = run_of(release_spec(P::SkipDependents));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    engine::settle(&mut run, NOW);
    let request = decide(&run, "approve", D::Approved, "c1");
    let _ = engine::apply_decision(&mut run, &request, NOW + 1).expect("decided");
    // The definition changed under the receipt: it no longer matches.
    run.definition_snapshot_sha256 = "0".repeat(64);
    engine::settle(&mut run, NOW + 2);
    assert_eq!(status(&run, "publish"), S::DependencySkipped);
}

#[test]
fn a_rejection_with_abort_stops_the_whole_run_and_fails_it() {
    let mut run = run_of(release_spec(P::Abort));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    engine::settle(&mut run, NOW);
    let request = decide(&run, "approve", D::Rejected, "c1");
    let _ = engine::apply_decision(&mut run, &request, NOW + 1).expect("decided");
    engine::settle(&mut run, NOW + 2);
    assert_eq!(status(&run, "approve"), S::ApprovalRejected);
    assert_eq!(status(&run, "publish"), S::DependencySkipped);
    // `notes` was already running: it finishes, then the run fails.
    finish(&mut run, "notes", S::Succeeded);
    engine::settle(&mut run, NOW + 3);
    assert_eq!(run.status, R::Failed);
}

#[test]
fn an_expired_approval_skips_descendants_even_past_a_continue_step() {
    let spec = v2(vec![
        step("approve", K::Approval, &[], P::SkipDependents),
        step("prep", K::Bot, &["approve"], P::Continue),
        step("ship", K::Bot, &["prep"], P::Continue),
        step("side", K::Bot, &[], P::Abort),
    ]);
    let mut run = run_of(spec);
    engine::settle(&mut run, NOW);
    assert_eq!(status(&run, "approve"), S::WaitingApproval);
    assert_eq!(engine::next_expiry(&run), Some(NOW + 86_400_000));
    finish(&mut run, "side", S::Succeeded);
    let (starts, _) = engine::settle(&mut run, NOW + 86_400_000);
    assert!(starts.is_empty());
    assert_eq!(status(&run, "approve"), S::ApprovalExpired);
    assert_eq!(status(&run, "prep"), S::DependencySkipped);
    assert_eq!(status(&run, "ship"), S::DependencySkipped);
    assert_eq!(run.status, R::Failed);
}

#[test]
fn bot_steps_respect_the_parallel_limit() {
    let spec = v2(vec![
        step("a", K::Bot, &[], P::Abort),
        step("b", K::Bot, &[], P::Abort),
        step("c", K::Bot, &[], P::Abort),
        step("ok", K::Approval, &["a"], P::Abort),
    ]);
    let mut run = run_of(spec);
    let (starts, _) = engine::settle(&mut run, NOW);
    assert_eq!(starts.len(), 2);
    let (again, _) = engine::settle(&mut run, NOW);
    assert!(again.is_empty(), "a running step is never started twice");
}

// ---- answers ----

#[test]
fn an_answer_checks_idempotency_before_the_revision_then_expiry() {
    let mut run = run_of(release_spec(P::Abort));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    engine::settle(&mut run, NOW);
    let first = decide(&run, "approve", D::Approved, "c1");
    assert!(matches!(
        engine::apply_decision(&mut run, &first, NOW + 1),
        Ok(Commit::Write(()))
    ));
    run.revision += 1;
    // The same answer under the same id replays even though its revision is now stale.
    assert!(matches!(
        engine::apply_decision(&mut run, &first, NOW + 2),
        Ok(Commit::Keep(()))
    ));
    // Another answer under that id is an idempotency conflict.
    let mut other = first.clone();
    other.decision = D::Rejected;
    match engine::apply_decision(&mut run, &other, NOW + 2) {
        Err(ScheduleError::Conflict(msg)) => assert!(msg.starts_with(engine::IDEMPOTENCY_CONFLICT)),
        other => panic!("expected idempotency conflict, got {:?}", other.err()),
    }
    // A new id with a stale revision is a conflict.
    let mut stale = first.clone();
    stale.client_request_id = "c2".into();
    assert!(matches!(
        engine::apply_decision(&mut run, &stale, NOW + 3),
        Err(ScheduleError::Conflict(_))
    ));
}

#[test]
fn an_answer_after_expiry_or_for_another_request_is_refused() {
    let mut run = run_of(release_spec(P::Abort));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    engine::settle(&mut run, NOW);
    let mut wrong = decide(&run, "approve", D::Approved, "c1");
    wrong.approval_request_id = "wfapr_other_approve".into();
    assert!(matches!(
        engine::apply_decision(&mut run, &wrong, NOW + 1),
        Err(ScheduleError::NotFound(_))
    ));
    let mut bot = decide(&run, "publish", D::Approved, "c2");
    bot.approval_request_id = workflow_approval_id(&run.run_id, "publish");
    assert!(engine::apply_decision(&mut run, &bot, NOW + 1).is_err());
    let late = decide(&run, "approve", D::Approved, "c3");
    assert!(matches!(
        engine::apply_decision(&mut run, &late, NOW + 86_400_000),
        Err(ScheduleError::Conflict(_))
    ));
    assert_eq!(status(&run, "approve"), S::WaitingApproval);
}

// ---- store, recovery, cancel ----

#[test]
fn the_store_commits_with_a_revision_and_keeps_nothing_on_keep_or_error() {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = RunStore::new(dir.path());
    let run = run_of(release_spec(P::Abort));
    store.create(&run).expect("create");
    assert!(matches!(
        store.create(&run),
        Err(ScheduleError::Conflict(_))
    ));
    let (_, after) = store
        .commit(&run.run_id, |r| {
            engine::settle(r, NOW);
            Ok(Commit::Write(()))
        })
        .expect("commit");
    assert_eq!(after.revision, 1);
    let (_, kept) = store
        .commit(&run.run_id, |_| Ok(Commit::Keep(())))
        .expect("keep");
    assert_eq!(kept.revision, 1);
    let failed: Result<((), RunRecord), _> = store.commit(&run.run_id, |r| {
        r.status = R::Succeeded;
        Err(ScheduleError::Internal("no".into()))
    });
    assert!(failed.is_err());
    assert_eq!(store.load(&run.run_id).expect("load").status, R::Running);
    assert!(matches!(
        store.load("../etc"),
        Err(ScheduleError::NotFound(_))
    ));
    assert_eq!(store.list().expect("list").len(), 1);
}

#[test]
fn recovery_fails_a_running_gate_closed_and_never_reruns_it() {
    let mut run = run_of(release_spec(P::Abort));
    run.gate = RoutineGate::Running;
    finish(&mut run, "notes", S::GateRunning);
    finish(&mut run, "build", S::Running);
    let (running, changed) = engine::recover(&mut run, NOW);
    assert!(changed);
    assert_eq!(running, vec!["build".to_owned()]);
    assert_eq!(status(&run, "notes"), S::Failed);
    assert_eq!(
        run.step("notes").and_then(|s| s.reason.clone()).as_deref(),
        Some("gate_script_outcome_uncertain")
    );
    assert_eq!(run.error.as_deref(), Some("gate_script_outcome_uncertain"));
}

#[test]
fn deleting_a_schedule_cancels_its_waiting_runs_and_their_approvals_fail_closed() {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = RunStore::new(dir.path());
    let mut run = run_of(release_spec(P::Abort));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    finish(&mut run, "notes", S::Succeeded);
    engine::settle(&mut run, NOW);
    assert_eq!(run.status, R::WaitingApproval);
    store.create(&run).expect("create");
    assert_eq!(cancel_runs_of_schedule(dir.path(), "other"), 0);
    assert_eq!(cancel_runs_of_schedule(dir.path(), "task-1"), 1);
    let after = store.load(&run.run_id).expect("load");
    assert_eq!(after.status, R::Cancelled);
    assert_eq!(status(&after, "approve"), S::Failed);
    assert_eq!(status(&after, "publish"), S::DependencySkipped);
    let view = run_view(&after);
    assert!(
        serde_json::to_string(&view)
            .expect("json")
            .contains("wfapr_")
    );
}

#[test]
fn the_run_view_carries_no_prompt_gate_or_output() {
    let mut spec = release_spec(P::Abort);
    if let spec::TeamRoutineStepV2::Bot(bot) = &mut spec.steps[0] {
        bot.gate_script = Some("SECRET_GATE_CMD".into());
        bot.prompt = "SECRET_PROMPT_BODY".into();
    }
    let mut run = run_of(spec);
    run.cwd = "/Users/someone/private".into();
    if let Some(step) = run.step_mut("build") {
        step.output_redacted = Some("SECRET_OUTPUT".into());
        step.rendered_prompt_or_inputs = Some("SECRET_PROMPT_BODY".into());
    }
    let json = serde_json::to_string(&run_view(&run)).expect("json");
    for secret in [
        "SECRET_GATE_CMD",
        "SECRET_PROMPT_BODY",
        "SECRET_OUTPUT",
        "/Users/someone",
    ] {
        assert!(!json.contains(secret), "{secret} leaked: {json}");
    }
}

// ---- save, catalog and trash ----

#[test]
fn saving_writes_v1_or_v2_and_switching_removes_the_other_file() {
    let dir = tempfile::tempdir().expect("tempdir");
    let saved = save_routine(
        dir.path(),
        input(vec![step("a", K::Bot, &[], P::Abort)]),
        false,
    )
    .expect("v1");
    assert_eq!(saved.format_version, 1);
    assert!(dir.path().join("team-routines/release.json").is_file());
    let dup = save_routine(
        dir.path(),
        input(vec![step("a", K::Bot, &[], P::Abort)]),
        false,
    );
    assert!(matches!(dup, Err(ScheduleError::Conflict(_))));
    let gated = input(vec![
        step("ok", K::Approval, &[], P::Abort),
        step("a", K::Bot, &["ok"], P::Abort),
    ]);
    assert_eq!(
        save_routine(dir.path(), gated, true)
            .expect("v2")
            .format_version,
        2
    );
    assert!(!dir.path().join("team-routines/release.json").exists());
    assert!(
        dir.path()
            .join("team-routines-v2/release.v2.json")
            .is_file()
    );
    let mut catalog = goat2_contracts::TeamRoutinesListResult::default();
    append_v2_catalog(dir.path(), &mut catalog);
    assert_eq!(catalog.routines.len(), 1);
    assert_eq!(catalog.routines[0].format_version, Some(2));
    assert_eq!(catalog.routines[0].steps[0].kind, Some(K::Approval));
    // A v1 reader never sees the v2 folder.
    let v1 = crate::team_routines::list_team_routines_for_ui(&dir.path().join("team-routines"))
        .expect("v1 list");
    assert!(v1.routines.is_empty());
}

#[test]
fn delete_is_refused_while_used_then_restores_unless_recreated() {
    let dir = tempfile::tempdir().expect("tempdir");
    let gated = input(vec![
        step("ok", K::Approval, &[], P::Abort),
        step("a", K::Bot, &["ok"], P::Abort),
    ]);
    save_routine(dir.path(), gated.clone(), false).expect("saved");
    let users = vec![(
        "team-routine:v2/release".to_owned(),
        Some("release".to_owned()),
    )];
    assert!(matches!(
        delete_routine(dir.path(), &users, "release", false),
        Err(ScheduleError::Conflict(_))
    ));
    let receipt = delete_routine(dir.path(), &users, "release", true).expect("forced");
    assert!(!dir.path().join("team-routines-v2/release.v2.json").exists());
    assert!(receipt.expires_at_ms > 0);
    // Recreated meanwhile: restoring would overwrite it, so it is a conflict.
    save_routine(dir.path(), gated, false).expect("recreated");
    assert!(matches!(
        restore_routine(dir.path(), &receipt.receipt_id),
        Err(ScheduleError::Conflict(_))
    ));
    let again = delete_routine(dir.path(), &[], "release", false).expect("deleted again");
    let restored = restore_routine(dir.path(), &again.receipt_id).expect("restored");
    assert_eq!(
        (restored.routine_id.as_str(), restored.format_version),
        ("release", 2)
    );
    assert!(
        dir.path()
            .join("team-routines-v2/release.v2.json")
            .is_file()
    );
    assert!(matches!(
        restore_routine(dir.path(), &again.receipt_id),
        Err(ScheduleError::NotFound(_))
    ));
}

#[test]
fn an_expired_receipt_cannot_be_restored() {
    let dir = tempfile::tempdir().expect("tempdir");
    save_routine(
        dir.path(),
        input(vec![step("a", K::Bot, &[], P::Abort)]),
        false,
    )
    .expect("saved");
    let (receipt, expires, _) =
        trash::trash_definition(dir.path(), "release", NOW).expect("trashed");
    assert!(matches!(
        trash::restore_definition(dir.path(), &receipt, expires),
        Err(ScheduleError::NotFound(_))
    ));
}

// ---- review round 1 fixes ----

#[test]
fn a_changed_definition_under_an_approved_receipt_starts_nothing() {
    let mut run = run_of(release_spec(P::Abort));
    engine::settle(&mut run, NOW);
    finish(&mut run, "build", S::Succeeded);
    finish(&mut run, "notes", S::Succeeded);
    engine::settle(&mut run, NOW);
    let request = decide(&run, "approve", D::Approved, "c1");
    let _ = engine::apply_decision(&mut run, &request, NOW + 1).expect("decided");
    // The stored downstream prompt is edited after the approval; the snapshot SHA is not.
    if let spec::TeamRoutineStepV2::Bot(bot) = &mut run.definition.steps[2] {
        bot.prompt = "delete everything".into();
    }
    let (starts, _) = engine::settle(&mut run, NOW + 2);
    assert!(starts.is_empty());
    assert_eq!(status(&run, "publish"), S::DependencySkipped);
    assert_eq!(run.error.as_deref(), Some(engine::INTEGRITY_FAILED));
    assert_eq!(run.status, R::Failed);
    let late = decide(&run, "approve", D::Approved, "c9");
    assert!(engine::apply_decision(&mut run, &late, NOW + 3).is_err());
}

#[test]
fn a_cancel_is_sticky_even_with_a_step_in_flight() {
    let spec = v2(vec![
        step("approve", K::Approval, &[], P::SkipDependents),
        step("ship", K::Bot, &["approve"], P::Abort),
        step("side", K::Bot, &[], P::Abort),
    ]);
    let mut run = run_of(spec);
    engine::settle(&mut run, NOW);
    assert_eq!(status(&run, "approve"), S::WaitingApproval);
    assert_eq!(status(&run, "side"), S::Running);
    assert!(engine::cancel_run(
        &mut run,
        "the schedule was deleted",
        NOW + 1
    ));
    assert_eq!(status(&run, "approve"), S::Failed);
    assert_eq!(status(&run, "ship"), S::DependencySkipped);
    let answer = decide(&run, "approve", D::Approved, "c1");
    assert!(engine::apply_decision(&mut run, &answer, NOW + 2).is_err());
    finish(&mut run, "side", S::Succeeded);
    let (starts, _) = engine::settle(&mut run, NOW + 3);
    assert!(starts.is_empty());
    assert_eq!(run.status, R::Cancelled);
}

#[test]
fn clients_see_fixed_reasons_and_no_paths() {
    let mut run = run_of(release_spec(P::Abort));
    if let Some(step) = run.step_mut("build") {
        step.status = S::Failed;
        step.reason = Some("sh: /Users/someone/bin/check: not found (exit 127)".into());
    }
    let approval_id = workflow_approval_id(&run.run_id, "approve");
    if let Some(step) = run.step_mut("approve") {
        step.status = S::WaitingApproval;
        step.approval = Some(super::run_store::ApprovalRecord {
            approval_request_id: approval_id,
            question: "Ship /home/someone/release/out.tar to prod? Then \"/Users/someone/x/y\", (C:\\Users\\me\\a.txt) and '~/notes/a.md'.".into(),
            requested_at_ms: NOW,
            expires_at_ms: NOW + 1,
            receipt: None,
        });
    }
    let json = serde_json::to_string(&run_view(&run)).expect("json");
    assert!(json.contains("the step failed"), "{json}");
    assert!(
        !json.contains("/Users/someone") && !json.contains("/home/someone"),
        "{json}"
    );
    assert!(json.contains("Ship [path] to prod?"), "{json}");
    assert_eq!(
        public_question("read path=/home/guest/private.txt now"),
        "read path=[path] now"
    );
    assert_eq!(
        public_question("see (/srv/a/b), done."),
        "see ([path]), done."
    );
    for leaked in ["/Users/someone", "C:\\\\Users", "~/notes"] {
        assert!(!json.contains(leaked), "{leaked} leaked: {json}");
    }
}

/// Round 4: file URIs, an `=` inside a path, UNC paths and quoted paths with spaces are all
/// replaced. A web address stays readable.
#[test]
fn a_question_hides_uris_unc_and_quoted_paths_with_spaces() {
    let cases = [
        ("open file:///home/guest/private.txt now", "open [path] now"),
        ("read /home/guest/key=value.txt.", "read [path]."),
        ("at:/home/guest/a.txt", "at:[path]"),
        (r"see \\fileserver\private\plan.docx?", "see [path]?"),
        (
            "ship '/home/guest/My Files/plan.txt' today",
            "ship '[path]' today",
        ),
        (
            "ship \"C:\\Users\\me\\My Docs\\a.txt\" today",
            "ship \"[path]\" today",
        ),
        ("Don't ship '/srv/a b/c' yet", "Don't ship '[path]' yet"),
        (
            "Deploy https://example.com/app/v2 now?",
            "Deploy https://example.com/app/v2 now?",
        ),
        (
            "Keep 'release notes' as written",
            "Keep 'release notes' as written",
        ),
    ];
    for (question, shown) in cases {
        assert_eq!(public_question(question), shown, "{question}");
    }
}

#[test]
fn one_firing_has_one_run_id() {
    let a = super::run_store::run_id_for("task-1", "sched:1");
    assert_eq!(a, super::run_store::run_id_for("task-1", "sched:1"));
    assert_ne!(a, super::run_store::run_id_for("task-1", "sched:2"));
    assert!(super::run_store::is_run_id(&a));
}

#[test]
fn a_reference_with_spaces_still_counts_as_using_the_routine() {
    assert!(schedule_uses_routine(
        &("team-routine: release".to_owned(), None),
        "release"
    ));
    assert!(!schedule_uses_routine(
        &("team-routine: other".to_owned(), None),
        "release"
    ));
}

#[test]
fn an_oversized_definition_is_refused_before_it_replaces_anything() {
    let dir = tempfile::tempdir().expect("tempdir");
    save_routine(
        dir.path(),
        input(vec![step("a", K::Bot, &[], P::Abort)]),
        false,
    )
    .expect("saved");
    let mut big = step("a", K::Bot, &[], P::Abort);
    big.prompt = "x".repeat(130 * 1024);
    assert!(save_routine(dir.path(), input(vec![big]), true).is_err());
    let kept =
        std::fs::read_to_string(dir.path().join("team-routines/release.json")).expect("kept");
    assert!(kept.contains("do a"));
}
