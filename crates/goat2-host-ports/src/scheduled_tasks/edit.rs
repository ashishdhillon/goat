//! The host-free half of the scheduled task service's create and update calls: request
//! validation and the next stored record. Moved out of goat2-host-core's
//! scheduled_tasks/runner.rs (host-core extraction Wave F); the service there keeps the store
//! lock, the write and the ticker wake-up.

use super::{
    CreateTaskRequest, GATE_SCRIPT_MAX_CHARS, LastRunStatus, MAX_GATE_TIMEOUT_MS,
    MIN_GATE_TIMEOUT_MS, ScheduleError, StoredNotificationPolicy, StoredSchedule, StoredTiming,
    TaskRecord, UpdateTaskRequest, compute_next_run_for, digest_webhook_secret,
};

/// The id an inline team routine definition declares: the scheduler parses the same body.
#[derive(serde::Deserialize)]
struct DeclaredRoutineId {
    id: String,
}

/// The team routine a schedule runs (B-17): `v2:<id>`, `v1:<id>` (a file reference) or
/// `inline:<id>` (the id an inline definition declares, read with the scheduler's JSON or TOML
/// parser). `None` for any other prompt, and for an inline definition whose id cannot be read.
pub fn team_routine_identity(prompt: &str, v2_ref: Option<&str>) -> Option<String> {
    if let Some(id) = v2_ref {
        return Some(format!("v2:{id}"));
    }
    let trimmed = prompt.trim();
    if let Some(id) = trimmed.strip_prefix("team-routine:v2/") {
        return Some(format!("v2:{}", id.trim()));
    }
    if let Some(id) = trimmed.strip_prefix("team-routine:") {
        return Some(format!("v1:{}", id.trim()));
    }
    let body = trimmed.strip_prefix("goat-team-routine/v1")?.trim();
    let declared: DeclaredRoutineId = if body.starts_with('{') {
        serde_json::from_str(body).ok()?
    } else {
        toml::from_str(body).ok()?
    };
    Some(format!("inline:{}", declared.id))
}

/// The routine a person's schedule claims (B-17): an inline definition whose id cannot be read is
/// refused, so it can never slip past the one-schedule rule.
pub fn claimed_team_routine(
    prompt: &str,
    v2_ref: Option<&str>,
) -> Result<Option<String>, ScheduleError> {
    match team_routine_identity(prompt, v2_ref) {
        None if prompt.trim().starts_with("goat-team-routine/") => Err(
            ScheduleError::InvalidRequest("the team routine's id could not be read".to_owned()),
        ),
        identity => Ok(identity),
    }
}

/// A team routine has one schedule (B-17): a second one for `identity` among `rows` (id, prompt,
/// v2 column), other than `except_id`, is refused definitively, so a client never retries it.
pub fn refuse_second_team_schedule(
    identity: &str,
    rows: &[(String, String, Option<String>)],
    except_id: Option<&str>,
) -> Result<(), ScheduleError> {
    let same = |(id, prompt, v2): &&(String, String, Option<String>)| {
        Some(id.as_str()) != except_id
            && team_routine_identity(prompt, v2.as_deref()).as_deref() == Some(identity)
    };
    match rows.iter().find(same) {
        Some((id, _, _)) => Err(ScheduleError::InvalidRequest(format!(
            "this team routine already has a schedule ({id}); remove it before scheduling the routine again"
        ))),
        None => Ok(()),
    }
}

/// A team routine approval (`wfapr_*`) is answered only with `decide_team_routine_approval` (B-17).
#[allow(clippy::result_large_err)] // reason: the shared CommandError every command refusal returns
pub fn deny_workflow_answer(request_id: &str) -> Result<(), crate::api::CommandError> {
    if !goat2_contracts::is_workflow_approval_id(request_id) {
        return Ok(());
    }
    let msg = "a team routine approval is answered with decide_team_routine_approval";
    Err(crate::api::command_error(
        crate::api::Reason::NotAllowed,
        msg,
    ))
}

pub fn normalize_gate_script(raw: Option<String>) -> Result<Option<String>, ScheduleError> {
    let Some(script) = raw else {
        return Ok(None);
    };
    let trimmed = script.trim();
    if trimmed.is_empty() {
        return Err(ScheduleError::InvalidRequest(
            "gateScript must be non-empty when provided".to_owned(),
        ));
    }
    if trimmed.contains('\0') {
        return Err(ScheduleError::InvalidRequest(
            "gateScript must not contain NUL bytes".to_owned(),
        ));
    }
    if trimmed.chars().count() > GATE_SCRIPT_MAX_CHARS {
        return Err(ScheduleError::InvalidRequest(format!(
            "gateScript must be at most {GATE_SCRIPT_MAX_CHARS} characters"
        )));
    }
    Ok(Some(trimmed.to_owned()))
}

pub fn normalize_gate_timeout_ms(raw: Option<u64>) -> Result<Option<u64>, ScheduleError> {
    let Some(ms) = raw else {
        return Ok(None);
    };
    if !(MIN_GATE_TIMEOUT_MS..=MAX_GATE_TIMEOUT_MS).contains(&ms) {
        return Err(ScheduleError::InvalidRequest(format!(
            "gateTimeoutMs must be between {MIN_GATE_TIMEOUT_MS} and {MAX_GATE_TIMEOUT_MS}"
        )));
    }
    Ok(Some(ms))
}

/// The record a valid schedule.create request stores (a fresh id, no runs yet). The clock is read
/// once, after the request was validated.
pub fn new_task_record(
    req: CreateTaskRequest,
    now_ms: impl FnOnce() -> i64,
) -> Result<TaskRecord, ScheduleError> {
    let project_id = req.project_id.trim();
    if project_id.is_empty() {
        return Err(ScheduleError::InvalidRequest(
            "projectId must be non-empty".to_owned(),
        ));
    }
    let title = req.title.trim();
    if title.is_empty() {
        return Err(ScheduleError::InvalidRequest(
            "title must be non-empty".to_owned(),
        ));
    }
    let prompt = req.prompt.trim();
    if prompt.is_empty() {
        return Err(ScheduleError::InvalidRequest(
            "prompt must be non-empty".to_owned(),
        ));
    }

    let bound_thread_id = req
        .bound_thread_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    if req.notification_policy == StoredNotificationPolicy::ImportantUpdates
        && bound_thread_id.is_none()
        && !req.fresh_session
    {
        return Err(ScheduleError::InvalidRequest(
            "notificationPolicy 'important_updates' requires a boundThreadId or freshSession"
                .to_owned(),
        ));
    }

    let mut schedule = req.schedule.validate_and_normalize()?;
    let is_webhook = schedule.is_webhook();

    let (webhook_token, webhook_secret_digest, webhook_signature_secret_ref) = if is_webhook {
        let token = goat2_host_kit::util::new_token();
        let secret_digest = req
            .webhook_secret
            .as_deref()
            .filter(|s| !s.is_empty())
            .map(digest_webhook_secret);
        let mut secret_ref = req
            .webhook_signature_secret_ref
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);

        if let Some(sig) = schedule.webhook_signature_mut() {
            if let Some(ref_val) = &secret_ref {
                sig.secret_ref = Some(ref_val.clone());
            } else if let Some(sig_ref) = sig
                .secret_ref
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                secret_ref = Some(sig_ref.to_owned());
                sig.secret_ref = secret_ref.clone();
            } else {
                sig.secret_ref = None;
            }
            if secret_digest.is_some() || secret_ref.is_some() {
                sig.secret_set = true;
            }
        }

        (Some(token), secret_digest, secret_ref)
    } else {
        (None, None, None)
    };

    let gate_script = normalize_gate_script(req.gate_script)?;
    let gate_timeout_ms = normalize_gate_timeout_ms(req.gate_timeout_ms)?;
    let team_routine_v2_ref = normalize_team_routine_v2_ref(req.team_routine_v2_ref, prompt)?;
    if team_routine_v2_ref.is_some() && gate_script.is_some() {
        return Err(ScheduleError::InvalidRequest(
            "a goat-team-routine/v2 schedule takes no gateScript; give the routine its own"
                .to_owned(),
        ));
    }
    let now_ms = now_ms();
    let id = goat2_host_kit::util::new_id("sched");
    let timing = StoredTiming::default();
    let next_run_at_ms = if req.enabled {
        compute_next_run_for(&id, &schedule, &timing, now_ms)
    } else {
        None
    };

    let record = TaskRecord {
        id,
        project_id: project_id.to_owned(),
        title: title.to_owned(),
        prompt: prompt.to_owned(),
        enabled: req.enabled,
        bound_thread_id,
        fresh_session: req.fresh_session,
        schedule,
        notification_policy: req.notification_policy,
        next_run_at_ms,
        last_run_status: LastRunStatus::Never,
        last_run: None,
        recent_runs: Vec::new(),
        last_run_error: None,
        run_count: 0,
        last_run_at_ms: None,
        webhook_token,
        webhook_secret_digest,
        webhook_signature_secret_ref,
        creator_model_selection: req.creator_model_selection.map(|s| s.without_persistence()),
        creator_runtime_mode: req.creator_runtime_mode,
        creator_cwd: req
            .creator_cwd
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        gate_script,
        gate_timeout_ms,
        team_routine_v2_ref,
        timing,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
    };

    Ok(record)
}

/// The existing record with a partial update applied (omitted fields kept), checked against the
/// caller's project and the notification policy rules.
pub fn updated_task_record(
    existing: TaskRecord,
    req: UpdateTaskRequest,
    now_ms: i64,
) -> Result<TaskRecord, ScheduleError> {
    if let Some(caller_pid) = req.caller_project_id.as_deref()
        && existing.project_id != caller_pid
    {
        return Err(ScheduleError::PermissionDenied(format!(
            "scheduled task '{}' belongs to a different project",
            req.id
        )));
    }

    let next_title = match req.title {
        Some(t) => {
            let trimmed = t.trim();
            if trimmed.is_empty() {
                return Err(ScheduleError::InvalidRequest(
                    "title must be non-empty".to_owned(),
                ));
            }
            trimmed.to_owned()
        }
        None => existing.title.clone(),
    };

    let next_prompt = match req.prompt {
        Some(p) => {
            let trimmed = p.trim();
            if trimmed.is_empty() {
                return Err(ScheduleError::InvalidRequest(
                    "prompt must be non-empty".to_owned(),
                ));
            }
            trimmed.to_owned()
        }
        None => existing.prompt.clone(),
    };
    // A v2 schedule's prompt is pinned to its reference, and no other schedule may take one.
    normalize_team_routine_v2_ref(existing.team_routine_v2_ref.clone(), &next_prompt)?;

    let next_enabled = req.enabled.unwrap_or(existing.enabled);
    let next_fresh_session = req.fresh_session.unwrap_or(existing.fresh_session);
    let next_policy = req
        .notification_policy
        .unwrap_or(existing.notification_policy);

    let explicit_unbind = matches!(req.bound_thread_id, Some(None));
    let next_bound_thread_id = match req.bound_thread_id {
        None => existing.bound_thread_id.clone(),
        Some(None) => None,
        Some(Some(tid)) => {
            let trimmed = tid.trim();
            if trimmed.is_empty() {
                return Err(ScheduleError::InvalidRequest(
                    "boundThreadId must be non-empty when provided".to_owned(),
                ));
            }
            Some(trimmed.to_owned())
        }
    };

    if explicit_unbind && next_policy == StoredNotificationPolicy::ImportantUpdates {
        return Err(ScheduleError::InvalidRequest(
            "cannot unbind a scheduled task with notificationPolicy 'important_updates' unless notificationPolicy is changed to 'all_runs' or 'failed_runs_only'".to_owned(),
        ));
    }
    if req.notification_policy == Some(StoredNotificationPolicy::ImportantUpdates)
        && next_bound_thread_id.is_none()
        && !next_fresh_session
    {
        return Err(ScheduleError::InvalidRequest(
            "notificationPolicy 'important_updates' requires a boundThreadId or freshSession"
                .to_owned(),
        ));
    }

    let was_webhook = existing.schedule.is_webhook();
    let schedule_replaced = req.schedule.is_some();
    let mut next_schedule = match req.schedule {
        Some(sched) => sched.validate_and_normalize()?,
        None => existing.schedule.clone(),
    };

    if schedule_replaced
        && let (
            StoredSchedule::Webhook {
                filters: old_filters,
                dedupe: old_dedupe,
                ..
            },
            StoredSchedule::Webhook {
                filters: new_filters,
                dedupe: new_dedupe,
                ..
            },
        ) = (&existing.schedule, &mut next_schedule)
    {
        if req.preserve_webhook_filters && new_filters.is_none() {
            *new_filters = old_filters.clone();
        }
        if req.preserve_webhook_dedupe && new_dedupe.is_none() {
            *new_dedupe = old_dedupe.clone();
        }
    }

    if let Some(filters_override) = req.webhook_filters {
        match &mut next_schedule {
            StoredSchedule::Webhook { filters, .. } => {
                *filters = match filters_override {
                    None => None,
                    Some(list) if list.is_empty() => None,
                    Some(list) => Some(list),
                };
            }
            _ => {
                return Err(ScheduleError::InvalidRequest(
                    "webhook filters can only be updated on a webhook scheduled task".to_owned(),
                ));
            }
        }
    }

    let is_webhook = next_schedule.is_webhook();
    let (next_webhook_token, next_webhook_secret_digest, mut next_webhook_secret_ref) =
        if !is_webhook {
            (None, None, None)
        } else {
            // Moving from non-webhook -> webhook rotates/generates a fresh opaque token.
            let token = if was_webhook {
                existing
                    .webhook_token
                    .clone()
                    .unwrap_or_else(goat2_host_kit::util::new_token)
            } else {
                goat2_host_kit::util::new_token()
            };

            let digest = match &req.webhook_secret {
                None => {
                    if was_webhook {
                        existing.webhook_secret_digest.clone()
                    } else {
                        None
                    }
                }
                Some(None) => None,
                Some(Some(raw)) if raw.is_empty() => None,
                Some(Some(raw)) => Some(digest_webhook_secret(raw)),
            };

            let secret_ref = match &req.webhook_signature_secret_ref {
                None => {
                    if was_webhook {
                        existing.webhook_signature_secret_ref.clone()
                    } else {
                        None
                    }
                }
                Some(None) => None,
                Some(Some(raw)) => {
                    let trimmed = raw.trim();
                    if trimmed.is_empty() {
                        None
                    } else {
                        Some(trimmed.to_owned())
                    }
                }
            };

            (Some(token), digest, secret_ref)
        };

    if let Some(sig) = next_schedule.webhook_signature_mut() {
        if req.webhook_signature_secret_ref.is_some() {
            sig.secret_ref = next_webhook_secret_ref.clone();
        } else if let Some(sig_ref) = sig
            .secret_ref
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            next_webhook_secret_ref = Some(sig_ref.to_owned());
            sig.secret_ref = next_webhook_secret_ref.clone();
        } else {
            sig.secret_ref = next_webhook_secret_ref.clone();
        }

        if next_webhook_secret_digest.is_some() || next_webhook_secret_ref.is_some() {
            sig.secret_set = true;
        } else if matches!(req.webhook_secret, Some(None))
            || matches!(req.webhook_signature_secret_ref, Some(None))
        {
            sig.secret_set = false;
        }
    }

    let schedule_changed = schedule_replaced && next_schedule != existing.schedule;
    let next_run_at_ms = if !next_enabled || is_webhook {
        None
    } else if !existing.enabled || schedule_changed || existing.next_run_at_ms.is_none() {
        compute_next_run_for(&existing.id, &next_schedule, &existing.timing, now_ms)
    } else {
        existing.next_run_at_ms
    };

    let next_gate_script = match req.gate_script {
        None => existing.gate_script.clone(),
        Some(None) => None,
        Some(Some(raw)) => normalize_gate_script(Some(raw))?,
    };
    if existing.team_routine_v2_ref.is_some() && next_gate_script.is_some() {
        return Err(ScheduleError::InvalidRequest(
            "a goat-team-routine/v2 schedule takes no gateScript; give the routine its own"
                .to_owned(),
        ));
    }
    let next_gate_timeout_ms = match req.gate_timeout_ms {
        None => existing.gate_timeout_ms,
        Some(None) => None,
        Some(Some(ms)) => normalize_gate_timeout_ms(Some(ms))?,
    };
    let next_creator_runtime_mode = req
        .creator_runtime_mode
        .or_else(|| existing.creator_runtime_mode.clone());
    let updated = TaskRecord {
        title: next_title,
        prompt: next_prompt,
        enabled: next_enabled,
        bound_thread_id: next_bound_thread_id,
        fresh_session: next_fresh_session,
        schedule: next_schedule,
        notification_policy: next_policy,
        next_run_at_ms,
        webhook_token: next_webhook_token,
        webhook_secret_digest: next_webhook_secret_digest,
        webhook_signature_secret_ref: next_webhook_secret_ref,
        creator_runtime_mode: next_creator_runtime_mode,
        gate_script: next_gate_script,
        gate_timeout_ms: next_gate_timeout_ms,
        updated_at_ms: now_ms,
        ..existing
    };

    Ok(updated)
}

/// Maps a [ScheduleError] to the WebSocket [crate::api::CommandError] envelope.
pub fn schedule_command_error(error: ScheduleError) -> crate::api::CommandError {
    use crate::api::{Reason, command_error};
    match error {
        // A team routine answer reusing its clientRequestId for another answer (B-17).
        ScheduleError::Conflict(msg) if msg.starts_with("idempotency_conflict") => {
            command_error(Reason::IdempotencyConflict, msg)
        }
        ScheduleError::NotFound(msg) => command_error(Reason::ScheduledTaskNotFound, msg),
        ScheduleError::InvalidRequest(msg) => command_error(Reason::InvalidRequest, msg),
        ScheduleError::PermissionDenied(msg) => command_error(Reason::NotAllowed, msg),
        ScheduleError::Conflict(msg) => command_error(Reason::ScheduledTaskBusy, msg),
        ScheduleError::Internal(msg) => command_error(Reason::Internal, msg),
    }
}

/// Validates wire [goat2_contracts::ScheduledTaskSchedule] fields before storage conversion.
pub fn validate_ws_schedule(
    schedule: &goat2_contracts::ScheduledTaskSchedule,
) -> Result<(), String> {
    use crate::mcp::schedule::{MIN_INTERVAL_MS, validate_time_of_day};
    use goat2_contracts::ScheduledTaskSchedule;
    match schedule {
        ScheduledTaskSchedule::Interval { every_ms } => {
            if *every_ms < MIN_INTERVAL_MS {
                return Err(format!(
                    "schedule.everyMs must be at least {MIN_INTERVAL_MS} (1 minute)"
                ));
            }
            Ok(())
        }
        ScheduledTaskSchedule::FixedTime {
            time_of_day,
            weekdays,
        } => {
            validate_time_of_day(time_of_day)?;
            if let Some(days) = weekdays {
                if days.is_empty() || days.len() > 7 {
                    return Err("schedule.weekdays must contain between 1 and 7 days".into());
                }
                let mut seen = [false; 7];
                for &d in days {
                    if d > 6 {
                        return Err("schedule.weekdays entries must be integers in 0..=6".into());
                    }
                    if seen[d as usize] {
                        return Err("schedule.weekdays must not contain duplicate days".into());
                    }
                    seen[d as usize] = true;
                }
            }
            Ok(())
        }
        ScheduledTaskSchedule::Webhook { .. } => Ok(()),
    }
}

/// Returns `true` if `prompt` selects a declarative team routine (any `goat-team-routine/` body,
/// `team-routine:<id>` or a v2 schedule's `team-routine:v2/<id>`).
pub fn is_team_routine_prompt(prompt: &str) -> bool {
    let trimmed = prompt.trim();
    trimmed.starts_with("goat-team-routine/") || trimmed.starts_with("team-routine:")
}

/// The prompt a v2 schedule keeps in the legacy column (B-17): a host before v2 reads it as a v1
/// reference whose id it refuses, so it never runs it as a prompt.
pub fn team_routine_v2_prompt(id: &str) -> String {
    format!("team-routine:v2/{id}")
}

/// A v2 routine reference: a routine id (1..=64 of `[A-Za-z0-9_-]`) whose schedule prompt is
/// exactly [team_routine_v2_prompt]. Nothing else may share the column.
pub fn normalize_team_routine_v2_ref(
    raw: Option<String>,
    prompt: &str,
) -> Result<Option<String>, ScheduleError> {
    let Some(id) = raw else {
        let trimmed = prompt.trim();
        if trimmed.starts_with("team-routine:v2/") {
            return Err(ScheduleError::InvalidRequest(
                "a goat-team-routine/v2 schedule needs teamRoutineV2Ref".to_owned(),
            ));
        }
        // Only v1 may travel inline; a later format is refused before it is stored.
        if trimmed.starts_with("goat-team-routine/")
            && !trimmed.starts_with("goat-team-routine/v1\n")
        {
            return Err(ScheduleError::InvalidRequest(
                "unsupported team routine format".to_owned(),
            ));
        }
        return Ok(None);
    };
    let safe = !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if !safe {
        return Err(ScheduleError::InvalidRequest(
            "teamRoutineV2Ref must be 1..=64 ASCII [A-Za-z0-9_-]".to_owned(),
        ));
    }
    if prompt.trim() != team_routine_v2_prompt(&id) {
        return Err(ScheduleError::InvalidRequest(format!(
            "a goat-team-routine/v2 schedule's prompt must be {}",
            team_routine_v2_prompt(&id)
        )));
    }
    Ok(Some(id))
}

/// Strips desktop-only `gate_script`, `gate_timeout_ms`, and inline team-routine bodies (which
/// may contain routine- or step-level gate commands) from any scheduled task views in a
/// [goat2_contracts::CommandValue] before sending to a phone or temporary-web socket.
pub fn strip_nonlocal_scheduled_task_fields(value: &mut goat2_contracts::CommandValue) {
    fn strip_task(task: &mut goat2_contracts::ScheduledTaskView) {
        task.gate_script = None;
        task.gate_timeout_ms = None;
        if task.prompt.trim_start().starts_with("goat-team-routine/") {
            task.prompt = "[team routine definition available on desktop]".to_owned();
        }
    }
    if let Some(tasks) = value.scheduled_tasks.as_mut() {
        for task in tasks {
            strip_task(task);
        }
    }
    if let Some(task) = value.scheduled_task.as_deref_mut() {
        strip_task(task);
    }
    if let Some(run) = value.scheduled_task_run.as_deref_mut() {
        strip_task(&mut run.task);
    }
    // A team routine approval's question is the routine author's text: it stays on the desktop,
    // where the person answers it (B-17).
    let strip_run = |run: &mut goat2_contracts::TeamRoutineRunSummaryView| {
        for approval in run.steps.iter_mut().filter_map(|s| s.approval.as_mut()) {
            approval.question = "[question available on desktop]".to_owned();
        }
    };
    if let Some(runs) = value.team_routine_runs.as_deref_mut() {
        runs.runs.iter_mut().for_each(strip_run);
    }
    if let Some(run) = value.team_routine_run.as_deref_mut() {
        strip_run(run);
    }
}

/// Resolves creator runtime mode on local WS `create_scheduled_task`, enforcing FullAccess for
/// `gateScript` and persisting FullAccess creator authority for unbound local-UI team routines
/// (never elevating above a bound thread's runtime mode).
pub fn resolve_ws_create_authority(
    bound_mode: Option<goat2_contracts::RuntimeMode>,
    has_gate_script: bool,
    is_team_routine: bool,
) -> Result<Option<goat2_contracts::RuntimeMode>, ScheduleError> {
    if has_gate_script {
        return match bound_mode {
            Some(goat2_contracts::RuntimeMode::FullAccess) | None => {
                Ok(Some(goat2_contracts::RuntimeMode::FullAccess))
            }
            Some(_) => Err(ScheduleError::PermissionDenied(
                "gateScript requires full-access runtime mode".to_owned(),
            )),
        };
    }
    if is_team_routine && bound_mode.is_none() {
        return Ok(Some(goat2_contracts::RuntimeMode::FullAccess));
    }
    Ok(bound_mode)
}

/// Validates merged task authority and project binding under the scheduled-task store lock on WS
/// `update_scheduled_task`, covering explicit gate edits as well as rebinding or unbinding while
/// retaining an existing `gateScript`.
pub fn prepare_ws_update_authority(
    existing: &TaskRecord,
    req: &mut UpdateTaskRequest,
    lookup_thread: impl Fn(&str) -> Option<(String, goat2_contracts::RuntimeMode)>,
) -> Result<(), ScheduleError> {
    let effective_bound = match &req.bound_thread_id {
        None => existing.bound_thread_id.clone(),
        Some(None) => None,
        Some(Some(tid)) => {
            let trimmed = tid.trim();
            if trimmed.is_empty() {
                return Err(ScheduleError::InvalidRequest(
                    "boundThreadId must be non-empty when provided".to_owned(),
                ));
            }
            let Some((bound_project, _)) = lookup_thread(trimmed) else {
                return Err(ScheduleError::NotFound(format!(
                    "bound thread '{trimmed}' not found"
                )));
            };
            if existing.project_id != bound_project {
                return Err(ScheduleError::InvalidRequest(
                    "boundThreadId belongs to a different project than the scheduled task"
                        .to_owned(),
                ));
            }
            Some(trimmed.to_owned())
        }
    };

    let effective_gate_script = match &req.gate_script {
        None => existing.gate_script.is_some(),
        Some(None) => false,
        Some(Some(_)) => true,
    };

    if effective_gate_script {
        if let Some(tid) = effective_bound.as_deref() {
            let bound_mode = lookup_thread(tid).map(|(_, mode)| mode);
            if !matches!(bound_mode, Some(goat2_contracts::RuntimeMode::FullAccess)) {
                return Err(ScheduleError::PermissionDenied(
                    "gateScript requires full-access runtime mode".to_owned(),
                ));
            }
        } else {
            match existing.creator_runtime_mode {
                Some(goat2_contracts::RuntimeMode::FullAccess) => {}
                Some(_) => {
                    return Err(ScheduleError::PermissionDenied(
                        "gateScript requires full-access runtime mode".to_owned(),
                    ));
                }
                None => {
                    if let Some(prev_tid) = existing.bound_thread_id.as_deref() {
                        let prev_mode = lookup_thread(prev_tid).map(|(_, mode)| mode);
                        if !matches!(prev_mode, Some(goat2_contracts::RuntimeMode::FullAccess)) {
                            return Err(ScheduleError::PermissionDenied(
                                "gateScript requires full-access runtime mode".to_owned(),
                            ));
                        }
                        req.creator_runtime_mode = Some(goat2_contracts::RuntimeMode::FullAccess);
                    } else if matches!(req.gate_script, Some(Some(_))) {
                        req.creator_runtime_mode = Some(goat2_contracts::RuntimeMode::FullAccess);
                    } else {
                        return Err(ScheduleError::PermissionDenied(
                            "gateScript requires full-access runtime mode".to_owned(),
                        ));
                    }
                }
            }
        }
    }

    let effective_prompt = req.prompt.as_deref().unwrap_or(existing.prompt.as_str());
    if req.prompt.is_some()
        && is_team_routine_prompt(effective_prompt)
        && effective_bound.is_none()
        && existing.creator_runtime_mode.is_none()
        && req.creator_runtime_mode.is_none()
    {
        req.creator_runtime_mode = Some(goat2_contracts::RuntimeMode::FullAccess);
    }

    Ok(())
}

/// Validates pure WS `create_scheduled_task` inputs and converts the schedule to [StoredSchedule].
#[allow(clippy::result_large_err)] // reason: wire command error envelope
pub fn validate_ws_create_fields(
    fresh_session: Option<bool>,
    prompt: &str,
    title: Option<&str>,
    project_id: Option<&str>,
    bound_thread_id: Option<&str>,
    schedule: goat2_contracts::ScheduledTaskSchedule,
) -> Result<(StoredSchedule, Option<String>, Option<String>), crate::api::CommandError> {
    use crate::api::{Reason, command_error};
    use crate::mcp::schedule::{
        MAX_ID_UTF16, validate_nonblank_bounded, validate_prompt, validate_title,
    };
    if fresh_session == Some(true) {
        return Err(command_error(
            Reason::NotAvailable,
            crate::unshipped::Unshipped::FreshSessionWsCreate.message(),
        ));
    }
    if let Err(msg) = validate_prompt(prompt) {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if let Some(t) = title
        && let Err(msg) = validate_title(t)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if let Some(pid) = project_id
        && let Err(msg) = validate_nonblank_bounded("projectId", pid, MAX_ID_UTF16)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if let Some(tid) = bound_thread_id
        && let Err(msg) = validate_nonblank_bounded("boundThreadId", tid, MAX_ID_UTF16)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if let Err(msg) = validate_ws_schedule(&schedule) {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    let stored_schedule: StoredSchedule = schedule.into();
    if stored_schedule.is_webhook() {
        return Err(command_error(
            Reason::NotAvailable,
            crate::unshipped::Unshipped::WebhookSchedule.message(),
        ));
    }
    let explicit_project_id = project_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let resolved_bound = bound_thread_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    Ok((stored_schedule, explicit_project_id, resolved_bound))
}

/// Validates pure WS `update_scheduled_task` inputs and converts an optional schedule.
#[allow(clippy::result_large_err)] // reason: wire command error envelope
pub fn validate_ws_update_fields(
    scheduled_task_id: &str,
    fresh_session: Option<bool>,
    prompt: Option<&str>,
    title: Option<&str>,
    schedule: Option<goat2_contracts::ScheduledTaskSchedule>,
) -> Result<Option<StoredSchedule>, crate::api::CommandError> {
    use crate::api::{Reason, command_error};
    use crate::mcp::schedule::{
        MAX_ID_UTF16, validate_nonblank_bounded, validate_prompt, validate_title,
    };
    if let Err(msg) = validate_nonblank_bounded("scheduledTaskId", scheduled_task_id, MAX_ID_UTF16)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if fresh_session == Some(true) {
        return Err(command_error(
            Reason::NotAvailable,
            crate::unshipped::Unshipped::FreshSessionWsUpdate.message(),
        ));
    }
    if let Some(p) = prompt
        && let Err(msg) = validate_prompt(p)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if let Some(t) = title
        && let Err(msg) = validate_title(t)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    if let Some(sched) = schedule.as_ref()
        && let Err(msg) = validate_ws_schedule(sched)
    {
        return Err(command_error(Reason::InvalidRequest, msg));
    }
    let stored_schedule = schedule.map(StoredSchedule::from);
    if stored_schedule
        .as_ref()
        .is_some_and(StoredSchedule::is_webhook)
    {
        return Err(command_error(
            Reason::NotAvailable,
            crate::unshipped::Unshipped::WebhookSchedule.message(),
        ));
    }
    Ok(stored_schedule)
}

#[cfg(test)]
mod team_routine_v2_ref_tests {
    use super::*;

    #[test]
    fn a_v2_reference_pins_its_prompt_and_no_other_schedule_takes_the_prompt() {
        assert_eq!(
            normalize_team_routine_v2_ref(Some("release".into()), "team-routine:v2/release")
                .unwrap(),
            Some("release".to_owned())
        );
        assert!(normalize_team_routine_v2_ref(Some("release".into()), "do the release").is_err());
        assert!(
            normalize_team_routine_v2_ref(Some("../x".into()), "team-routine:v2/../x").is_err()
        );
        assert!(normalize_team_routine_v2_ref(None, "team-routine:v2/release").is_err());
        assert_eq!(
            normalize_team_routine_v2_ref(None, "summarize").unwrap(),
            None
        );
        assert!(is_team_routine_prompt("goat-team-routine/v2\n{}"));
    }
    #[test]
    fn an_inline_later_format_or_a_gate_on_a_v2_schedule_is_refused() {
        assert!(normalize_team_routine_v2_ref(None, "goat-team-routine/v2\n{}").is_err());
        assert!(normalize_team_routine_v2_ref(None, "goat-team-routine/v1 {}").is_err());
        assert!(normalize_team_routine_v2_ref(None, "goat-team-routine/v1\n{}").is_ok());
    }
    #[test]
    fn a_team_routine_is_known_by_its_reference_or_declared_id() {
        let id = |prompt: &str, v2: Option<&str>| team_routine_identity(prompt, v2);
        assert_eq!(
            id("team-routine:v2/release", Some("release")).as_deref(),
            Some("v2:release")
        );
        assert_eq!(
            id("team-routine:v2/release", None).as_deref(),
            Some("v2:release")
        );
        assert_eq!(
            id(" team-routine:release ", None).as_deref(),
            Some("v1:release")
        );
        let json = "goat-team-routine/v1\n{\"id\":\"daily\",\"name\":\"Daily\"}";
        assert_eq!(id(json, None).as_deref(), Some("inline:daily"));
        let toml = "goat-team-routine/v1\nname = \"Daily\"\nid = \"daily\"\n[[steps]]\nid = \"a\"";
        assert_eq!(id(toml, None).as_deref(), Some("inline:daily"));
        assert_eq!(id("Summarize the inbox", None), None);
        // Round 9: read by the TOML parser, as the scheduler reads it (quoted keys, comments).
        let quoted = "goat-team-routine/v1\n\"id\" = \"daily\"\nname = \"Daily\"";
        assert_eq!(id(quoted, None).as_deref(), Some("inline:daily"));
        let commented = "goat-team-routine/v1\nid = \"daily\" # updated on weekdays\nname = \"D\"";
        assert_eq!(id(commented, None).as_deref(), Some("inline:daily"));
        // A person's inline definition without a readable id is refused; other prompts pass.
        assert!(claimed_team_routine("goat-team-routine/v1\nname = \"x\"", None).is_err());
        assert!(claimed_team_routine("goat-team-routine/v1\n{\"id\":1}", None).is_err());
        assert_eq!(claimed_team_routine("Summarize", None).unwrap(), None);
    }
    /// B-17: an approval's question is author text that may name local files, so neither the run
    /// list nor a decided run sent to a phone or temporary web client carries it.
    #[test]
    fn a_phone_never_receives_an_approval_question() {
        let question = r"Ship file:///home/guest/private.txt and \\srv\share\key=value.txt?";
        let run = serde_json::json!({
            "runId": "r", "routineId": "release", "routineName": "Release",
            "status": "waiting_approval", "revision": 3, "startedAtMs": 1,
            "steps": [{"stepId": "ok", "kind": "approval", "status": "waiting_approval",
                "approval": {"approvalRequestId": "wfapr_r_ok", "question": question,
                    "requestedAtMs": 1, "expiresAtMs": 2}}]
        });
        let mut value: goat2_contracts::CommandValue = serde_json::from_value(serde_json::json!({
            "teamRoutineRuns": {"runs": [run.clone()]}, "teamRoutineRun": run
        }))
        .unwrap();
        assert!(
            serde_json::to_string(&value)
                .unwrap()
                .contains("private.txt")
        );
        strip_nonlocal_scheduled_task_fields(&mut value);
        let sent = serde_json::to_string(&value).unwrap();
        assert!(
            !sent.contains("private") && !sent.contains("key=value"),
            "{sent}"
        );
        assert!(!sent.contains("guest") && !sent.contains("share"), "{sent}");
        let listed = &value.team_routine_runs.as_ref().unwrap().runs[0];
        let decided = value.team_routine_run.as_ref().unwrap();
        for run in [listed, &**decided] {
            let approval = run.steps[0].approval.as_ref().unwrap();
            assert_eq!(approval.question, "[question available on desktop]");
            assert_eq!(approval.approval_request_id, "wfapr_r_ok");
        }
    }
}
