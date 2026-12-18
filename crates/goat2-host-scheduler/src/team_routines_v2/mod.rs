//! `goat-team-routine/v2` (B-17): team routines with a human-only approval step, run from a
//! durable record. [spec] parses and checks definitions, [run_store] keeps runs, [engine] is the
//! pure state machine, [executor] runs it on the host and [trash] keeps deleted definitions for 7
//! days. The functions here are what the scheduler port serves to the host's frames.

pub mod engine;
pub mod executor;
pub mod frames;
pub mod run_store;
pub mod spec;
#[cfg(test)]
mod tests;
pub mod trash;

use std::path::Path;

use goat2_contracts::{
    TeamRoutineApprovalView, TeamRoutineDefinitionInput, TeamRoutineDeleteReceipt,
    TeamRoutineRestoreResult, TeamRoutineRunStepSummaryView, TeamRoutineRunSummaryView,
    TeamRoutineRunsListResult, TeamRoutineSaveResult, TeamRoutineStepKind,
};
use goat2_host_ports::scheduled_tasks::ScheduleError;

use engine::DecideRequest;
use run_store::{Commit, MAX_LISTED_RUNS, RunRecord, RunStore};
use spec::{SavedDefinition, TeamRoutineStepV2, v2_dir, v2_file_name};

const MAX_REASON_CHARS: usize = 160;

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// The reasons a client may see: fixed phrases the host wrote. Anything else (a gate's stderr, an
/// engine message, a local path) becomes a generic phrase.
fn public_reason(reason: &str) -> String {
    const KNOWN: [&str; 10] = [
        "the approval expired",
        "the approval was rejected",
        "skipped due to failed dependency",
        "an approval above this step was not granted",
        "gate_script_outcome_uncertain",
        "step_outcome_uncertain_after_restart",
        "the schedule was deleted",
        "the routine was deleted",
        "the run was cancelled",
        engine::INTEGRITY_FAILED,
    ];
    if KNOWN.contains(&reason) {
        return reason.to_owned();
    }
    if reason.starts_with("step '") && reason.ends_with("' ended the run") && reason.len() < 100 {
        return short(reason);
    }
    "the step failed".to_owned()
}

/// A question as clients see it: redacted, with every local path in it replaced, wherever it sits
/// in a word (`path=/home/x/y`, `file://` URIs, UNC paths, quoted with spaces, bracketed, followed by
/// punctuation).
fn public_question(question: &str) -> String {
    scrub_paths(&scrub_quoted_paths(&goat2_secret_redaction::redact_text(
        question,
    )))
    .chars()
    .take(spec::MAX_APPROVAL_QUESTION_CHARS)
    .collect()
}

fn path_char(c: char) -> bool {
    c.is_alphanumeric()
        || matches!(
            c,
            '/' | '\\' | '.' | '_' | '-' | '~' | ':' | '+' | '@' | '%' | '='
        )
}

fn looks_like_path(run: &str) -> bool {
    let b = run.as_bytes();
    (run.starts_with('/') && run[1..].contains('/'))
        || run.starts_with("~/")
        || run.starts_with("\\\\")
        || run
            .get(..5)
            .is_some_and(|s| s.eq_ignore_ascii_case("file:"))
        || (b.len() > 3
            && b[0].is_ascii_alphabetic()
            && b[1] == b':'
            && matches!(b[2], b'\\' | b'/'))
}

/// A quoted span that starts with a path (`'/home/a/My Files/x.txt'`) becomes `'[path]'`, spaces
/// and all.
fn scrub_quoted_paths(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(open) = rest.find(['\'', '"', '`']) {
        let quote = rest[open..].chars().next().unwrap_or('"');
        out.push_str(&rest[..=open]);
        rest = &rest[open + 1..];
        if let Some(close) = rest.find(quote)
            && looks_like_path(rest[..close].trim_start())
        {
            out.push_str("[path]");
            out.push(quote);
            rest = &rest[close + 1..];
        }
    }
    out.push_str(rest);
    out
}

/// One run of path characters: the path inside it (from its start, or after the first `key=` or
/// `key:` prefix where a path begins, before trailing sentence punctuation) becomes `[path]`. A web
/// address (`https://`) is kept.
fn scrub_run(run: &str, out: &mut String) {
    let body = run.trim_end_matches(['.', ':', ',']);
    let tail = &run[body.len()..];
    let mut starts = std::iter::once(0).chain(
        body.match_indices(['=', ':'])
            .map(|(i, _)| i + 1)
            .filter(|&i| i < body.len() && !body[i..].starts_with("//")),
    );
    match starts.find(|&i| looks_like_path(&body[i..])) {
        Some(start) => {
            out.push_str(&body[..start]);
            out.push_str("[path]");
            out.push_str(tail);
        }
        None => out.push_str(run),
    }
}

/// Replaces every local path in `text` with `[path]`.
fn scrub_paths(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut run = String::new();
    for c in text.chars() {
        if path_char(c) {
            run.push(c);
        } else {
            scrub_run(&run, &mut out);
            run.clear();
            out.push(c);
        }
    }
    scrub_run(&run, &mut out);
    out
}

fn short(text: &str) -> String {
    goat2_secret_redaction::redact_text(text)
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .take(MAX_REASON_CHARS)
        .collect()
}

/// The redacted view of a run: no gate script, prompt, path or output.
pub fn run_view(run: &RunRecord) -> TeamRoutineRunSummaryView {
    let steps = run
        .definition
        .steps
        .iter()
        .filter_map(|def| {
            let state = run.step(def.id())?;
            let (kind, bot_id) = match def {
                TeamRoutineStepV2::Bot(bot) => (
                    TeamRoutineStepKind::Bot,
                    state.bot_id.clone().or_else(|| bot.bot_id.clone()),
                ),
                TeamRoutineStepV2::Approval(_) => (TeamRoutineStepKind::Approval, None),
            };
            Some(TeamRoutineRunStepSummaryView {
                step_id: state.step_id.clone(),
                kind,
                depends_on: def.depends_on().to_vec(),
                bot_id,
                status: state.status,
                reason: state.reason.as_deref().map(public_reason),
                approval: state.approval.as_ref().map(|a| TeamRoutineApprovalView {
                    approval_request_id: a.approval_request_id.clone(),
                    question: public_question(&a.question),
                    requested_at_ms: a.requested_at_ms,
                    expires_at_ms: a.expires_at_ms,
                    decision: a.receipt.as_ref().map(|r| r.decision),
                    decided_at_ms: a.receipt.as_ref().map(|r| r.decided_at_ms),
                }),
            })
        })
        .collect();
    TeamRoutineRunSummaryView {
        run_id: run.run_id.clone(),
        routine_id: run.routine_id.clone(),
        routine_name: short(&run.definition.name),
        status: run.status,
        revision: run.revision,
        started_at_ms: run.started_at_ms,
        finished_at_ms: run.finished_at_ms,
        steps,
    }
}

/// The newest runs (at most 50), of one routine when `routine_id` is set.
pub fn list_runs(
    data_dir: &Path,
    routine_id: Option<&str>,
) -> Result<TeamRoutineRunsListResult, ScheduleError> {
    let runs = RunStore::new(data_dir)
        .list()?
        .iter()
        .filter(|run| routine_id.is_none_or(|id| run.routine_id == id))
        .take(MAX_LISTED_RUNS)
        .map(run_view)
        .collect();
    Ok(TeamRoutineRunsListResult { runs })
}

fn write_definition(path: &Path, bytes: &[u8]) -> Result<(), ScheduleError> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| ScheduleError::Internal(format!("create routine folder: {e}")))?;
    }
    goat2_host_kit::durable_fs::write_file_atomic(path, bytes)
        .map_err(|e| ScheduleError::Internal(format!("write team routine: {e}")))
}

/// Saves an editor definition: v1 JSON when it has no approval step, v2 otherwise. A routine with
/// that id is a conflict unless `replace`; the other format's files of that id are removed after
/// the new file is durable (a schedule that still names the old format then fails closed).
pub fn save_routine(
    data_dir: &Path,
    input: TeamRoutineDefinitionInput,
    replace: bool,
) -> Result<TeamRoutineSaveResult, ScheduleError> {
    let saved = spec::definition_from_input(input)?;
    let encoded = match &saved {
        SavedDefinition::V1(spec) => serde_json::to_vec_pretty(spec),
        SavedDefinition::V2(spec) => serde_json::to_vec_pretty(spec),
    }
    .map_err(|e| ScheduleError::Internal(format!("encode team routine: {e}")))?;
    if encoded.len() > 128 * 1024 {
        return Err(ScheduleError::InvalidRequest(
            "team routine definition exceeds maximum allowed size".into(),
        ));
    }
    let id = match &saved {
        SavedDefinition::V1(spec) => spec.id.clone(),
        SavedDefinition::V2(spec) => spec.id.clone(),
    };
    let (existing, _) = trash::definition_files(data_dir, &id);
    if !existing.is_empty() && !replace {
        return Err(ScheduleError::Conflict(format!(
            "a team routine '{id}' already exists"
        )));
    }
    let encode = |value: Result<Vec<u8>, serde_json::Error>| {
        value.map_err(|e| ScheduleError::Internal(format!("encode team routine: {e}")))
    };
    let (keep, format_version) = match &saved {
        SavedDefinition::V1(spec) => {
            let name = format!("{id}.json");
            write_definition(
                &data_dir.join("team-routines").join(&name),
                &encode(serde_json::to_vec_pretty(spec))?,
            )?;
            (("team-routines".to_owned(), name), 1)
        }
        SavedDefinition::V2(spec) => {
            let name = v2_file_name(&id);
            write_definition(
                &v2_dir(data_dir).join(&name),
                &encode(serde_json::to_vec_pretty(spec))?,
            )?;
            ((spec::TEAM_ROUTINE_V2_DIR.to_owned(), name), 2)
        }
    };
    for (folder, name) in existing {
        if (folder.as_str(), name.as_str()) != (keep.0.as_str(), keep.1.as_str()) {
            std::fs::remove_file(data_dir.join(&folder).join(&name)).map_err(|e| {
                ScheduleError::Internal(format!("remove superseded routine file: {e}"))
            })?;
        }
    }
    Ok(TeamRoutineSaveResult {
        routine_id: id,
        format_version,
    })
}

/// Adds the valid v2 routines to the desktop catalog, and an issue per file that does not parse.
pub fn append_v2_catalog(data_dir: &Path, result: &mut goat2_contracts::TeamRoutinesListResult) {
    let dir = v2_dir(data_dir);
    let Ok(true) = goat2_host_kit::durable_fs::ensure_regular_dir_nofollow(&dir) else {
        return;
    };
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return;
    };
    let mut names: Vec<String> = entries
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.ends_with(spec::TEAM_ROUTINE_V2_SUFFIX))
        .collect();
    names.sort();
    for name in names.into_iter().take(128) {
        let Some(id) = name.strip_suffix(spec::TEAM_ROUTINE_V2_SUFFIX) else {
            continue;
        };
        match spec::load_team_routine_v2(data_dir, id) {
            Ok(spec) if !result.routines.iter().any(|r| r.id == spec.id) => {
                let file = format!("{}/{name}", spec::TEAM_ROUTINE_V2_DIR);
                result
                    .routines
                    .push(spec::spec_v2_to_wire_view(spec, Some(file)));
            }
            Ok(_) => result.issues.push(goat2_contracts::TeamRoutineParseIssue {
                file: name,
                error: "a v1 routine with this id shadows the v2 file".into(),
            }),
            Err(error) => result.issues.push(goat2_contracts::TeamRoutineParseIssue {
                file: name,
                error: short(&error.to_string()),
            }),
        }
    }
    result.routines.sort_by(|a, b| a.id.cmp(&b.id));
}

/// A person's answer: committed (idempotency, revision, approval checks in [engine::apply_decision]),
/// then the run is driven on in the background. Answers the committed run.
pub fn decide(
    runner: &crate::runner::Runner,
    host: &crate::core::Host,
    request: DecideRequest,
) -> Result<TeamRoutineRunSummaryView, ScheduleError> {
    let store = RunStore::new(&host.options().data_dir);
    executor::cancel_if_unscheduled(runner, &store, &request.run_id)?;
    let (_, run) = store.commit(&request.run_id, |run| {
        engine::apply_decision(run, &request, now_ms())
    })?;
    let (runner, host_c, run_id) = (runner.clone(), host.clone(), run.run_id.clone());
    let task = tokio::spawn(async move {
        if let Err(error) = executor::drive(runner, host_c, run_id).await {
            tracing::warn!(%error, "team routine run not driven after an answer");
        }
    });
    host.track(&task);
    Ok(run_view(&run))
}

/// Cancels the waiting runs `matches` selects; their approvals fail closed. Answers how many.
fn cancel_waiting_runs(data_dir: &Path, reason: &str, matches: impl Fn(&RunRecord) -> bool) -> u32 {
    let store = RunStore::new(data_dir);
    let Ok(runs) = store.list() else {
        return 0;
    };
    let mut cancelled = 0;
    for run in runs.iter().filter(|run| matches(run)) {
        let done = store.commit(&run.run_id, |run| {
            Ok(if engine::cancel_run(run, reason, now_ms()) {
                Commit::Write(true)
            } else {
                Commit::Keep(false)
            })
        });
        match done {
            Ok((true, _)) => cancelled += 1,
            Ok(_) => {}
            Err(error) => tracing::warn!(%error, "waiting team routine run not cancelled"),
        }
    }
    cancelled
}

/// A deleted schedule's waiting v2 runs are cancelled (B-17).
pub fn cancel_runs_of_schedule(data_dir: &Path, task_id: &str) -> u32 {
    cancel_waiting_runs(data_dir, "the schedule was deleted", |run| {
        run.task_id == task_id
    })
}

/// Whether a schedule with this prompt and v2 column runs routine `id`.
pub fn schedule_uses_routine((prompt, v2_ref): &(String, Option<String>), id: &str) -> bool {
    v2_ref.as_deref() == Some(id)
        || prompt
            .trim()
            .strip_prefix(crate::team_routines::TEAM_ROUTINE_REF_PREFIX)
            .map(str::trim)
            == Some(id)
}

/// The v1 run summary the scheduler records for a firing: a run that waits for a person was
/// dispatched (its outcome shows in the runs list), a cancelled one failed.
pub fn v1_summary(run: &RunRecord) -> crate::team_routines::TeamRoutineRunRecord {
    use crate::team_routines::{TeamRoutineRunStatus as V1, TeamStepResult, TeamStepStatus};
    use goat2_contracts::{TeamRoutineRunStatus as V2, TeamRoutineRunStepStatus as S};
    let status = match run.status {
        V2::GateSkipped => V1::GateSkipped,
        V2::Succeeded | V2::Running | V2::WaitingApproval => V1::Succeeded,
        V2::Failed | V2::Cancelled => V1::Failed,
    };
    let steps = run
        .steps
        .iter()
        .map(|s| TeamStepResult {
            step_id: s.step_id.clone(),
            bot_id: s.bot_id.clone(),
            thread_id: s.thread_id.clone(),
            status: match s.status {
                S::Succeeded => TeamStepStatus::Succeeded,
                S::GateSkipped => TeamStepStatus::GateSkipped,
                S::Failed | S::ApprovalRejected | S::ApprovalExpired => TeamStepStatus::Failed,
                _ => TeamStepStatus::DependencySkipped,
            },
            output: None,
            error: s.reason.clone(),
        })
        .collect();
    let error = (status == V1::Failed).then(|| {
        run.error
            .clone()
            .unwrap_or_else(|| "the team routine run failed".into())
    });
    crate::team_routines::TeamRoutineRunRecord {
        routine_id: run.routine_id.clone(),
        firing_id: run.firing_id.clone(),
        status,
        steps,
        error,
    }
}

/// Moves a definition to the trash. Refused while `schedules` still run it unless `force`;
/// waiting runs of the routine are cancelled.
pub fn delete_routine(
    data_dir: &Path,
    schedules: &[(String, Option<String>)],
    id: &str,
    force: bool,
) -> Result<TeamRoutineDeleteReceipt, ScheduleError> {
    if !crate::team_routines::is_safe_routine_id(id) {
        return Err(ScheduleError::InvalidRequest(format!(
            "invalid team routine id '{id}'"
        )));
    }
    let users = schedules
        .iter()
        .filter(|t| schedule_uses_routine(t, id))
        .count();
    if users > 0 && !force {
        return Err(ScheduleError::Conflict(format!(
            "team routine '{id}' is used by {users} schedule(s); delete them first or force"
        )));
    }
    let (receipt_id, expires_at_ms, _) = trash::trash_definition(data_dir, id, now_ms())?;
    let cancelled_runs = cancel_waiting_runs(data_dir, "the routine was deleted", |run| {
        run.routine_id == id
    });
    Ok(TeamRoutineDeleteReceipt {
        receipt_id,
        routine_id: id.to_owned(),
        expires_at_ms,
        cancelled_runs,
    })
}

/// Restores a deleted definition (a conflict when the id exists again).
pub fn restore_routine(
    data_dir: &Path,
    receipt_id: &str,
) -> Result<TeamRoutineRestoreResult, ScheduleError> {
    let (routine_id, format_version) = trash::restore_definition(data_dir, receipt_id, now_ms())?;
    Ok(TeamRoutineRestoreResult {
        routine_id,
        format_version,
    })
}
