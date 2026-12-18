//! Running v2 team routines from their durable record (B-17). Every step goes record-first: a
//! commit marks it (`GateRunning`, `Running`, `WaitingApproval`) before anything runs, and a
//! second commit stores its result. A run that waits for a person parks; an answer
//! (`decide_team_routine_approval`), the approval's expiry or a host restart drives it on.

use std::collections::BTreeMap;
use std::path::Path;
use std::time::Duration;

use goat2_contracts::{RuntimeMode, TeamRoutineRunStepStatus as S};
use goat2_host_ports::scheduled_tasks::ScheduleError;
use tokio::task::JoinSet;

use super::engine::{self, StartBot};
use super::run_store::{Commit, RoutineGate, RunRecord, RunStore, new_run, run_id_for};
use super::spec::{TeamRoutineSpecV2, TeamRoutineStepV2};
use crate::core::Host;
use crate::gate_script::{GateDecision, GateExecutionRequest, run_gate_script};
use crate::runner::Runner;
use crate::team_routines::{
    MAX_STEP_OUTPUT_BYTES, TeamStepResult, TeamStepStatus, execute_single_step, render_step_prompt,
};

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn cap(text: &str) -> String {
    let redacted = goat2_secret_redaction::redact_text(text);
    if redacted.len() <= MAX_STEP_OUTPUT_BYTES {
        return redacted;
    }
    let mut end = MAX_STEP_OUTPUT_BYTES;
    while !redacted.is_char_boundary(end) {
        end -= 1;
    }
    redacted[..end].to_owned()
}

fn store(host: &Host) -> RunStore {
    RunStore::new(&host.options().data_dir)
}

/// The client request id of a step's input (`team:<routine>:<firing>:<step>`), as v1 uses: the
/// target thread's actor admits it once.
pub fn step_request_id(run: &RunRecord, step_id: &str) -> String {
    format!(
        "{}{}:{}:{step_id}",
        goat2_host_ports::scheduled_tasks::TEAM_STEP_PREFIX,
        run.routine_id,
        run.firing_id
    )
}

/// Starts a run of `spec` for one firing: the routine gate (committed as running first), then
/// [drive]. Answers the record as it stands when the run finished or parked.
#[allow(clippy::too_many_arguments)] // reason: a firing binds runner, host, spec, schedule, firing, folder, ceiling and outer gate output
pub async fn start(
    runner: &Runner,
    host: &Host,
    spec: TeamRoutineSpecV2,
    task_id: &str,
    firing_id: &str,
    cwd: &Path,
    caller_mode: &RuntimeMode,
    outer_gate_output: Option<String>,
) -> Result<RunRecord, ScheduleError> {
    spec.validate()?;
    if !spec.enabled {
        return Err(ScheduleError::PermissionDenied(format!(
            "team routine '{}' is disabled",
            spec.id
        )));
    }
    let store = store(host);
    // One run per firing: a replay finds the run it started and drives it on instead of running a
    // gate again.
    let run_id = run_id_for(task_id, firing_id);
    if let Ok(existing) = store.load(&run_id) {
        return reconcile_existing(runner, host, existing).await;
    }
    let gate = spec.gate_script.clone();
    let gate_timeout = spec.gate_timeout_ms;
    let mut run = new_run(
        run_id.clone(),
        firing_id,
        task_id,
        spec,
        caller_mode.clone(),
        cwd,
        now_ms(),
        outer_gate_output.as_deref().map(cap),
    )?;
    if gate.is_some() {
        run.gate = RoutineGate::Running;
    }
    if let Err(error) = store.create(&run) {
        return match store.load(&run_id) {
            Ok(existing) => reconcile_existing(runner, host, existing).await,
            Err(_) => Err(error),
        };
    }
    if let Some(script) = gate.as_deref() {
        let decision = run_gate_script(GateExecutionRequest {
            task_id: &run.routine_id,
            firing_id,
            script,
            cwd,
            timeout_ms: gate_timeout,
            effective_runtime_mode: caller_mode,
        })
        .await;
        let (_, after) = store.commit(&run.run_id, |run| {
            run.gate = RoutineGate::Passed;
            match decision {
                GateDecision::SkipNoop { .. } => {
                    run.status = goat2_contracts::TeamRoutineRunStatus::GateSkipped;
                    run.finished_at_ms = Some(now_ms());
                    for step in &mut run.steps {
                        step.status = S::GateSkipped;
                    }
                }
                GateDecision::Failed { error } => {
                    run.error = Some(cap(&error));
                }
                GateDecision::Proceed { output } => {
                    if let Some(out) = output {
                        let joined = match run.gate_output_redacted.take() {
                            Some(prev) => format!("{prev}\n{out}"),
                            None => out,
                        };
                        run.gate_output_redacted = Some(cap(&joined));
                    }
                }
            }
            Ok(Commit::Write(()))
        })?;
        run = after;
        if run.status.is_terminal() {
            return Ok(run);
        }
    }
    drive(runner.clone(), host.clone(), run.run_id.clone()).await
}

/// A firing that already has a run: a routine gate left running fails closed (never runs again),
/// anything else is driven on.
async fn reconcile_existing(
    runner: &Runner,
    host: &Host,
    existing: RunRecord,
) -> Result<RunRecord, ScheduleError> {
    if existing.status.is_terminal() {
        return Ok(existing);
    }
    let store = store(host);
    store.commit(&existing.run_id, |run| {
        let (_, changed) = engine::recover(run, now_ms());
        Ok(if changed {
            Commit::Write(())
        } else {
            Commit::Keep(())
        })
    })?;
    drive(runner.clone(), host.clone(), existing.run_id).await
}

/// Cancels the run when its schedule is gone (deleted by any path, not only the one that tells
/// the scheduler), so it never starts another step or takes an answer.
pub(super) fn cancel_if_unscheduled(
    runner: &Runner,
    store: &RunStore,
    run_id: &str,
) -> Result<(), ScheduleError> {
    let run = store.load(run_id)?;
    if run.status.is_terminal() || runner.0.get_task(&run.task_id)?.is_some() {
        return Ok(());
    }
    store.commit(run_id, |run| {
        Ok(
            if engine::cancel_run(run, "the schedule was deleted", now_ms()) {
                Commit::Write(())
            } else {
                Commit::Keep(())
            },
        )
    })?;
    Ok(())
}

/// Advances the run until nothing more can start: it finished, or it waits for a person (an
/// expiry timer is then armed). Safe to call concurrently for one run: every start is claimed in
/// a commit under the run's lock, so no step starts twice.
pub async fn drive(runner: Runner, host: Host, run_id: String) -> Result<RunRecord, ScheduleError> {
    let store = store(&host);
    let mut tasks: JoinSet<Result<(), ScheduleError>> = JoinSet::new();
    loop {
        cancel_if_unscheduled(&runner, &store, &run_id)?;
        let (starts, run) = store.commit(&run_id, |run| {
            let (starts, changed) = engine::settle(run, now_ms());
            Ok(if changed {
                Commit::Write(starts)
            } else {
                Commit::Keep(starts)
            })
        })?;
        for StartBot(step_id) in starts {
            let (runner, host, run_id) = (runner.clone(), host.clone(), run_id.clone());
            tasks.spawn(async move { run_bot_step(&runner, &host, &run_id, &step_id).await });
        }
        match tasks.join_next().await {
            Some(Ok(Err(error))) => tracing::warn!(%error, "team routine step not recorded"),
            Some(Err(error)) => tracing::warn!(%error, "team routine step task ended"),
            Some(Ok(Ok(()))) => {}
            None => {
                if engine::next_expiry(&run).is_some() {
                    arm_expiry(&runner, &host, &run);
                }
                return Ok(run);
            }
        }
    }
}

/// Wakes the run when its soonest waiting approval expires, so the expiry is recorded and the
/// steps below it are skipped without anyone looking.
pub fn arm_expiry(runner: &Runner, host: &Host, run: &RunRecord) {
    let Some(at) = engine::next_expiry(run) else {
        return;
    };
    let wait = u64::try_from(at.saturating_sub(now_ms())).unwrap_or(0);
    let (runner, host_c, run_id) = (runner.clone(), host.clone(), run.run_id.clone());
    let task = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(wait.saturating_add(50))).await;
        if let Err(error) = drive(runner, host_c, run_id).await {
            tracing::warn!(%error, "team routine approval expiry not recorded");
        }
    });
    host.track(&task);
}

fn upstream(run: &RunRecord) -> BTreeMap<String, TeamStepResult> {
    run.steps
        .iter()
        .filter(|s| s.status.is_terminal())
        .map(|s| {
            let status = match s.status {
                S::Succeeded => TeamStepStatus::Succeeded,
                S::GateSkipped => TeamStepStatus::GateSkipped,
                S::DependencySkipped => TeamStepStatus::DependencySkipped,
                _ => TeamStepStatus::Failed,
            };
            let result = TeamStepResult {
                step_id: s.step_id.clone(),
                bot_id: s.bot_id.clone(),
                thread_id: s.thread_id.clone(),
                status,
                output: s.output_redacted.clone(),
                error: s.reason.clone(),
            };
            (s.step_id.clone(), result)
        })
        .collect()
}

async fn run_bot_step(
    runner: &Runner,
    host: &Host,
    run_id: &str,
    step_id: &str,
) -> Result<(), ScheduleError> {
    let store = store(host);
    let run = store.load(run_id)?;
    let Some(TeamRoutineStepV2::Bot(def)) = run
        .definition
        .steps
        .iter()
        .find(|s| s.id() == step_id)
        .cloned()
    else {
        return Err(ScheduleError::Internal(format!(
            "step '{step_id}' is not a bot step"
        )));
    };
    let cwd = std::path::PathBuf::from(&run.cwd);
    let mut prompt_extra: Option<String> = None;
    if let Some(script) = def.gate_script.as_deref() {
        let step_firing = format!("{}:{}", run.firing_id, def.id);
        let decision = run_gate_script(GateExecutionRequest {
            task_id: &run.routine_id,
            firing_id: &step_firing,
            script,
            cwd: &cwd,
            timeout_ms: def.gate_timeout_ms,
            effective_runtime_mode: &run.caller_runtime_ceiling,
        })
        .await;
        let proceed = matches!(decision, GateDecision::Proceed { .. });
        store.commit(run_id, |run| {
            let step = run
                .step_mut(step_id)
                .ok_or_else(|| ScheduleError::Internal("step vanished".into()))?;
            match decision {
                GateDecision::SkipNoop { .. } => step.status = S::GateSkipped,
                GateDecision::Failed { error } => {
                    step.status = S::Failed;
                    step.reason = Some(cap(&error));
                }
                GateDecision::Proceed { output } => {
                    step.status = S::Running;
                    step.gate_output_redacted = output.as_deref().map(cap);
                    prompt_extra = output;
                }
            }
            Ok(Commit::Write(()))
        })?;
        if !proceed {
            return Ok(());
        }
    }
    let run = store.load(run_id)?;
    let mut prompt = render_step_prompt(
        &def.prompt,
        run.gate_output_redacted.as_deref(),
        &upstream(&run),
        &run.run_nonce,
    );
    if let Some(out) = prompt_extra {
        let nonce = uuid::Uuid::new_v4().simple().to_string();
        prompt = crate::gate_script::append_framed_gate_output(&prompt, &out, &nonce);
    }
    // The target thread is recorded before its input is sent, so a restart can check that
    // thread's log for the input instead of guessing.
    let target = match &def.bot_id {
        Some(raw) => host.bot(&goat2_contracts::BotId::new(raw.clone())),
        None => host
            .bots_snapshot()
            .into_iter()
            .find(|b| b.role == goat2_contracts::BotRole::Main),
    };
    let thread = target.map(|bot| bot.session_thread_id.as_str().to_owned());
    store.commit(run_id, |run| {
        if let Some(step) = run.step_mut(step_id) {
            step.rendered_prompt_or_inputs = Some(cap(&prompt));
            step.thread_id = thread;
        }
        Ok(Commit::Write(()))
    })?;
    let mut ungated = def.clone();
    ungated.gate_script = None;
    let result = execute_single_step(
        runner,
        host,
        &run.routine_id,
        &run.task_id,
        &run.firing_id,
        &ungated,
        prompt,
        &cwd,
        &run.caller_runtime_ceiling,
    )
    .await;
    store.commit(run_id, |run| {
        let step = run
            .step_mut(step_id)
            .ok_or_else(|| ScheduleError::Internal("step vanished".into()))?;
        step.status = match result.status {
            TeamStepStatus::Succeeded => S::Succeeded,
            TeamStepStatus::GateSkipped => S::GateSkipped,
            TeamStepStatus::DependencySkipped => S::DependencySkipped,
            TeamStepStatus::Failed => S::Failed,
        };
        step.bot_id = result.bot_id.clone().or(step.bot_id.take());
        step.thread_id = result.thread_id.clone().or(step.thread_id.take());
        step.output_redacted = result.output.as_deref().map(cap);
        step.reason = result.error.as_deref().map(cap);
        Ok(Commit::Write(()))
    })?;
    Ok(())
}

/// After a host restart: every run that was not over is reconciled from its record alone. A gate
/// that was running fails closed; a step whose input the target thread already admitted fails
/// closed as `step_outcome_uncertain_after_restart` (its turn is never sent again); a step whose
/// input never arrived goes back to pending and starts again; waiting approvals keep waiting
/// (or expire). Then each run is driven on.
pub async fn recover_all(runner: Runner, host: Host) {
    let store = store(&host);
    let ids = match store.run_ids() {
        Ok(ids) => ids,
        Err(error) => {
            tracing::warn!(%error, "team routine runs not recovered");
            return;
        }
    };
    for run_id in ids {
        if let Err(error) = recover_one(&runner, &host, &store, &run_id).await {
            tracing::warn!(%error, run_id, "team routine run not recovered");
        }
    }
}

async fn recover_one(
    runner: &Runner,
    host: &Host,
    store: &RunStore,
    run_id: &str,
) -> Result<(), ScheduleError> {
    let (running, run) = store.commit(run_id, |run| {
        let (running, changed) = engine::recover(run, now_ms());
        Ok(if changed {
            Commit::Write(running)
        } else {
            Commit::Keep(running)
        })
    })?;
    if run.status.is_terminal() {
        return Ok(());
    }
    for step_id in running {
        let thread = run.step(&step_id).and_then(|s| s.thread_id.clone());
        let key = step_request_id(&run, &step_id);
        // A gated step's gate already passed; running it again could repeat its effect, and the
        // exact post-gate input is not kept, so it fails closed unless its input already arrived.
        let gated = run.definition.steps.iter().any(|s| {
            s.id() == step_id
                && matches!(s, TeamRoutineStepV2::Bot(bot) if bot.gate_script.is_some())
        });
        let admitted = match thread {
            Some(thread) => host
                .input_with_key(&goat2_contracts::ThreadId::new(thread), &key)
                .await
                .map(|found| found.is_some())
                .unwrap_or(true),
            // Without a thread the step may still have been sent: fail closed.
            None => true,
        };
        store.commit(run_id, |run| {
            if let Some(step) = run.step_mut(&step_id) {
                if admitted {
                    step.status = S::Failed;
                    step.reason = Some("step_outcome_uncertain_after_restart".into());
                } else if gated {
                    step.status = S::Failed;
                    step.reason = Some("gate_script_outcome_uncertain".into());
                } else {
                    step.status = S::Pending;
                }
            }
            Ok(Commit::Write(()))
        })?;
    }
    let (runner, host_c, run_id) = (runner.clone(), host.clone(), run_id.to_owned());
    let task = tokio::spawn(async move {
        if let Err(error) = drive(runner, host_c, run_id).await {
            tracing::warn!(%error, "team routine run not resumed");
        }
    });
    host.track(&task);
    Ok(())
}
