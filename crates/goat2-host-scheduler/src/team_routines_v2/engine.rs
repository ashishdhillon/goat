//! The pure state machine of a v2 run (B-17). [settle] works out everything the record implies
//! at `now` (expired approvals, the approval barrier, aborts and skips, which steps start, the
//! run status) and marks the steps it starts, so the caller commits that in one write before it
//! runs anything. [apply_decision] is a person's answer: idempotency first, then the revision,
//! then the approval itself.

use goat2_contracts::{
    TeamRoutineApprovalDecision, TeamRoutineRunStatus, TeamRoutineRunStepStatus as S,
    workflow_approval_id,
};
use goat2_host_ports::scheduled_tasks::ScheduleError;
use sha2::Digest;

use super::run_store::{ApprovalReceipt, ApprovalRecord, Commit, DecisionReceipt, RunRecord};
use super::spec::{ApprovalFailurePolicy, TeamRoutineStepV2};
use crate::team_routines::StepFailurePolicy;

/// A bot step [settle] marked started: the caller runs its gate (when it is `GateRunning`) and
/// then its turn.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartBot(pub String);

const APPROVAL_NOT_GRANTED: &str = "an approval above this step was not granted";

fn approval_granted(run: &RunRecord, approval_id: &str) -> bool {
    let Some(step) = run.step(approval_id) else {
        return false;
    };
    let expected = workflow_approval_id(&run.run_id, approval_id);
    step.status == S::Succeeded
        && step
            .approval
            .as_ref()
            .and_then(|a| a.receipt.as_ref().map(|r| (a, r)))
            .is_some_and(|(approval, receipt)| {
                receipt.decision == TeamRoutineApprovalDecision::Approved
                    && approval.approval_request_id == expected
                    && receipt.approval_request_id == expected
                    && receipt.step_id == approval_id
                    && receipt.definition_snapshot_sha256 == run.definition_snapshot_sha256
                    && receipt.decided_at_ms < approval.expires_at_ms
            })
}

/// Why a step that failed or was refused stops the whole run, if it does.
fn abort_reason(run: &RunRecord) -> Option<String> {
    for def in &run.definition.steps {
        let Some(step) = run.step(def.id()) else {
            continue;
        };
        let aborts = match def {
            TeamRoutineStepV2::Bot(bot) => {
                step.status == S::Failed && bot.on_failure == StepFailurePolicy::Abort
            }
            TeamRoutineStepV2::Approval(approval) => {
                matches!(
                    step.status,
                    S::ApprovalRejected | S::ApprovalExpired | S::Failed
                ) && approval.on_failure == ApprovalFailurePolicy::Abort
            }
        };
        if aborts {
            return Some(format!("step '{}' ended the run", def.id()));
        }
    }
    None
}

enum Readiness {
    Wait,
    Skip(String),
    Ready,
}

fn readiness(run: &RunRecord, def: &TeamRoutineStepV2) -> Readiness {
    let mut failed_dep_blocks = false;
    for dep in def.depends_on() {
        let Some(state) = run.step(dep) else {
            return Readiness::Skip(format!("unknown dependency '{dep}'"));
        };
        if !state.status.is_terminal() {
            return Readiness::Wait;
        }
        if matches!(state.status, S::Failed | S::DependencySkipped) {
            let continues = run.definition.steps.iter().any(|s| {
                s.id() == dep
                    && matches!(s, TeamRoutineStepV2::Bot(b) if b.on_failure == StepFailurePolicy::Continue)
            });
            failed_dep_blocks |= !continues;
        }
    }
    // The hard barrier: no step below an approval starts without that approval's matching positive
    // receipt, whatever any step's failure policy says.
    for approval in run.definition.approval_ancestors(def.id()) {
        let Some(state) = run.step(&approval) else {
            return Readiness::Skip(APPROVAL_NOT_GRANTED.into());
        };
        if !state.status.is_terminal() {
            return Readiness::Wait;
        }
        if !approval_granted(run, &approval) {
            return Readiness::Skip(APPROVAL_NOT_GRANTED.into());
        }
    }
    if failed_dep_blocks {
        return Readiness::Skip("skipped due to failed dependency".into());
    }
    Readiness::Ready
}

fn settle_once(run: &mut RunRecord, now_ms: i64, starts: &mut Vec<StartBot>) -> bool {
    let mut changed = false;
    for step in &mut run.steps {
        if step.status == S::WaitingApproval
            && step
                .approval
                .as_ref()
                .is_some_and(|a| a.receipt.is_none() && now_ms >= a.expires_at_ms)
        {
            step.status = S::ApprovalExpired;
            step.reason = Some("the approval expired".into());
            changed = true;
        }
    }
    if run.error.is_none()
        && let Some(reason) = abort_reason(run)
    {
        run.error = Some(reason);
        changed = true;
    }
    let stopping = run.error.is_some() || run.status == TeamRoutineRunStatus::Cancelled;
    let mut running = run
        .steps
        .iter()
        .filter(|s| matches!(s.status, S::GateRunning | S::Running))
        .count();
    let definition = run.definition.clone();
    for def in &definition.steps {
        if run.step(def.id()).is_none_or(|s| s.status != S::Pending) {
            continue;
        }
        if stopping {
            let reason = run
                .error
                .clone()
                .unwrap_or_else(|| "the run was cancelled".into());
            if let Some(step) = run.step_mut(def.id()) {
                step.status = S::DependencySkipped;
                step.reason = Some(reason);
            }
            changed = true;
            continue;
        }
        match readiness(run, def) {
            Readiness::Wait => {}
            Readiness::Skip(reason) => {
                if let Some(step) = run.step_mut(def.id()) {
                    step.status = S::DependencySkipped;
                    step.reason = Some(reason);
                }
                changed = true;
            }
            Readiness::Ready => match def {
                TeamRoutineStepV2::Approval(approval) => {
                    let id = workflow_approval_id(&run.run_id, &approval.id);
                    let expires = now_ms
                        .saturating_add(i64::try_from(approval.timeout_ms()).unwrap_or(i64::MAX));
                    if let Some(step) = run.step_mut(&approval.id) {
                        step.status = S::WaitingApproval;
                        step.approval = Some(ApprovalRecord {
                            approval_request_id: id,
                            question: goat2_secret_redaction::redact_text(&approval.prompt),
                            requested_at_ms: now_ms,
                            expires_at_ms: expires,
                            receipt: None,
                        });
                    }
                    changed = true;
                }
                TeamRoutineStepV2::Bot(bot) => {
                    if running >= definition.max_parallel_steps.max(1) {
                        continue;
                    }
                    running += 1;
                    if let Some(step) = run.step_mut(&bot.id) {
                        step.status = if bot.gate_script.is_some() {
                            S::GateRunning
                        } else {
                            S::Running
                        };
                        step.bot_id = bot.bot_id.clone();
                    }
                    starts.push(StartBot(bot.id.clone()));
                    changed = true;
                }
            },
        }
    }
    changed
}

/// Whether the stored definition is still the one the run started with: version, ids, a valid DAG
/// and the snapshot SHA-256 the approval receipts are bound to, recomputed now.
pub fn integrity_ok(run: &RunRecord) -> bool {
    run.definition_version == 2
        && run.routine_id == run.definition.id
        && run.definition.validate().is_ok()
        && run
            .definition
            .snapshot_sha256()
            .is_ok_and(|sha| sha == run.definition_snapshot_sha256)
        && run.steps.len() == run.definition.steps.len()
        && run
            .steps
            .iter()
            .zip(&run.definition.steps)
            .all(|(state, def)| state.step_id == def.id())
}

/// The reason a run fails when its stored definition no longer matches its snapshot.
pub const INTEGRITY_FAILED: &str = "definition_integrity_failed";

/// Settles `run` at `now_ms`. Returns the bot steps it marked started and whether the record
/// changed (the caller writes it only then). A run whose definition fails [integrity_ok] starts
/// nothing more and fails.
pub fn settle(run: &mut RunRecord, now_ms: i64) -> (Vec<StartBot>, bool) {
    let mut starts = Vec::new();
    let mut changed = false;
    if run.status.is_terminal() && run.status != TeamRoutineRunStatus::Cancelled {
        return (starts, false);
    }
    if !integrity_ok(run) && run.error.as_deref() != Some(INTEGRITY_FAILED) {
        run.error = Some(INTEGRITY_FAILED.into());
        for step in &mut run.steps {
            if matches!(step.status, S::Pending | S::WaitingApproval) {
                step.status = S::DependencySkipped;
                step.reason = Some(INTEGRITY_FAILED.into());
            }
        }
        changed = true;
    }
    // Skips and approvals can free further steps in the same instant.
    for _ in 0..=run.steps.len() {
        if !settle_once(run, now_ms, &mut starts) {
            break;
        }
        changed = true;
    }
    let all_done = run.steps.iter().all(|s| s.status.is_terminal());
    let status = if run.status == TeamRoutineRunStatus::Cancelled {
        TeamRoutineRunStatus::Cancelled
    } else if all_done {
        let bad = run.error.is_some()
            || run.steps.iter().any(|s| {
                matches!(
                    s.status,
                    S::Failed | S::ApprovalRejected | S::ApprovalExpired
                )
            });
        if bad {
            TeamRoutineRunStatus::Failed
        } else {
            TeamRoutineRunStatus::Succeeded
        }
    } else if run
        .steps
        .iter()
        .any(|s| matches!(s.status, S::GateRunning | S::Running))
    {
        TeamRoutineRunStatus::Running
    } else if run.steps.iter().any(|s| s.status == S::WaitingApproval) {
        TeamRoutineRunStatus::WaitingApproval
    } else {
        TeamRoutineRunStatus::Running
    };
    if status != run.status {
        run.status = status;
        changed = true;
    }
    if all_done && run.finished_at_ms.is_none() {
        run.finished_at_ms = Some(now_ms);
        changed = true;
    }
    (starts, changed)
}

/// The soonest time a waiting approval expires.
pub fn next_expiry(run: &RunRecord) -> Option<i64> {
    run.steps
        .iter()
        .filter(|s| s.status == S::WaitingApproval)
        .filter_map(|s| s.approval.as_ref().map(|a| a.expires_at_ms))
        .min()
}

/// A person's answer to one approval.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecideRequest {
    pub client_request_id: String,
    pub run_id: String,
    pub step_id: String,
    pub approval_request_id: String,
    pub decision: TeamRoutineApprovalDecision,
    pub expected_revision: u64,
}

impl DecideRequest {
    /// What a repeat under the same `clientRequestId` must match (the revision is excluded: a
    /// repeat after the commit names the revision it saw before).
    pub fn sha256(&self) -> String {
        let decision = match self.decision {
            TeamRoutineApprovalDecision::Approved => "approved",
            TeamRoutineApprovalDecision::Rejected => "rejected",
        };
        let canonical = format!(
            "{}\n{}\n{}\n{decision}",
            self.run_id, self.step_id, self.approval_request_id
        );
        format!("{:x}", sha2::Sha256::digest(canonical.as_bytes()))
    }
}

/// Idempotency conflicts carry this prefix so the host answers `idempotency_conflict`.
pub const IDEMPOTENCY_CONFLICT: &str = "idempotency_conflict";

/// Applies `request` to `run` at `now_ms`: an earlier answer under the same id replays (a
/// different one under it is an idempotency conflict), then the revision must match, then the
/// step must be this run's waiting approval with this request id, not yet expired.
pub fn apply_decision(
    run: &mut RunRecord,
    request: &DecideRequest,
    now_ms: i64,
) -> Result<Commit<()>, ScheduleError> {
    if !integrity_ok(run) {
        return Err(ScheduleError::Conflict(INTEGRITY_FAILED.into()));
    }
    let sha = request.sha256();
    if let Some(prior) = run.decisions.get(&request.client_request_id) {
        return if prior.request_sha256 == sha {
            Ok(Commit::Keep(()))
        } else {
            Err(ScheduleError::Conflict(format!(
                "{IDEMPOTENCY_CONFLICT}: this clientRequestId already answered differently"
            )))
        };
    }
    if run.status.is_terminal() {
        return Err(ScheduleError::Conflict("this run is over".into()));
    }
    if run.revision != request.expected_revision {
        return Err(ScheduleError::Conflict(format!(
            "the run changed (revision {}, expected {}); reload it",
            run.revision, request.expected_revision
        )));
    }
    let expected_id = workflow_approval_id(&run.run_id, &request.step_id);
    if request.approval_request_id != expected_id
        || !run
            .definition
            .steps
            .iter()
            .any(|s| s.id() == request.step_id && s.is_approval())
    {
        return Err(ScheduleError::NotFound(
            "no such approval in this run".into(),
        ));
    }
    let snapshot = run.definition_snapshot_sha256.clone();
    let revision_after = run.revision + 1;
    let step = run
        .step_mut(&request.step_id)
        .ok_or_else(|| ScheduleError::NotFound("no such approval in this run".into()))?;
    let Some(approval) = step.approval.as_mut() else {
        return Err(ScheduleError::Conflict(
            "this approval is not waiting".into(),
        ));
    };
    if step.status != S::WaitingApproval || approval.receipt.is_some() {
        return Err(ScheduleError::Conflict(
            "this approval is already settled".into(),
        ));
    }
    if approval.approval_request_id != expected_id {
        return Err(ScheduleError::NotFound(
            "no such approval in this run".into(),
        ));
    }
    if now_ms >= approval.expires_at_ms {
        return Err(ScheduleError::Conflict("this approval expired".into()));
    }
    approval.receipt = Some(ApprovalReceipt {
        decision: request.decision,
        approval_request_id: expected_id,
        definition_snapshot_sha256: snapshot,
        step_id: request.step_id.clone(),
        decided_at_ms: now_ms,
        client_request_id: request.client_request_id.clone(),
    });
    match request.decision {
        TeamRoutineApprovalDecision::Approved => step.status = S::Succeeded,
        TeamRoutineApprovalDecision::Rejected => {
            step.status = S::ApprovalRejected;
            step.reason = Some("the approval was rejected".into());
        }
    }
    run.decisions.insert(
        request.client_request_id.clone(),
        DecisionReceipt {
            request_sha256: sha,
            revision_after,
        },
    );
    Ok(Commit::Write(()))
}

/// Cancels a run that is not over (its schedule or definition was deleted): waiting approvals fail
/// closed, nothing pending starts, and the cancel is sticky: a step still in flight finishes, but
/// the run never starts another step or takes an answer. Returns whether it changed.
pub fn cancel_run(run: &mut RunRecord, reason: &str, now_ms: i64) -> bool {
    if run.status.is_terminal() {
        return false;
    }
    for step in &mut run.steps {
        match step.status {
            S::WaitingApproval => {
                step.status = S::Failed;
                step.reason = Some(reason.to_owned());
            }
            S::Pending => {
                step.status = S::DependencySkipped;
                step.reason = Some(reason.to_owned());
            }
            _ => {}
        }
    }
    run.status = TeamRoutineRunStatus::Cancelled;
    run.error = Some(reason.to_owned());
    if run.steps.iter().all(|s| s.status.is_terminal()) {
        run.finished_at_ms = Some(now_ms);
    }
    true
}

/// After a restart: a gate that was running has an unknown outcome and fails closed without
/// running again; the same for the routine gate. Returns the bot steps that were `Running` (the
/// caller checks the target thread's log before deciding) and whether the record changed. The
/// next drive settles the rest.
pub fn recover(run: &mut RunRecord, now_ms: i64) -> (Vec<String>, bool) {
    let mut changed = false;
    if run.status.is_terminal() {
        return (Vec::new(), false);
    }
    if run.gate == super::run_store::RoutineGate::Running {
        run.gate = super::run_store::RoutineGate::Passed;
        run.error = Some("gate_script_outcome_uncertain".into());
        changed = true;
    }
    let mut running = Vec::new();
    for step in &mut run.steps {
        match step.status {
            S::GateRunning => {
                step.status = S::Failed;
                step.reason = Some("gate_script_outcome_uncertain".into());
                changed = true;
            }
            S::Running => running.push(step.step_id.clone()),
            _ => {}
        }
    }
    let _ = now_ms;
    (running, changed)
}
