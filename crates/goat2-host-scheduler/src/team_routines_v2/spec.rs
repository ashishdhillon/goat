//! The `goat-team-routine/v2` definition (B-17): a v1 DAG whose steps may also be human-only
//! approval steps. A v2 file lives in `<dataDir>/team-routines-v2/<id>.v2.json`, a folder no host
//! before v2 reads, and every struct refuses unknown fields so neither version reads the other.

use std::collections::{BTreeSet, HashMap};
use std::path::{Path, PathBuf};

use goat2_contracts::{
    TEAM_ROUTINE_APPROVAL_DEFAULT_TIMEOUT_MS, TEAM_ROUTINE_APPROVAL_MAX_TIMEOUT_MS,
    TEAM_ROUTINE_APPROVAL_MIN_TIMEOUT_MS, TeamRoutineDefinitionInput, TeamRoutineStepFailurePolicy,
    TeamRoutineStepInput, TeamRoutineStepKind,
};
use goat2_host_ports::scheduled_tasks::{ScheduleError, StoredSchedule};
use serde::{Deserialize, Serialize};

use crate::team_routines::{StepFailurePolicy, TeamRoutineSpec, TeamRoutineStep};

/// The `format` every v2 file carries.
pub const TEAM_ROUTINE_V2_FORMAT: &str = "goat-team-routine/v2";
/// Folder of v2 definitions under the data dir.
pub const TEAM_ROUTINE_V2_DIR: &str = "team-routines-v2";
/// File suffix of a v2 definition.
pub const TEAM_ROUTINE_V2_SUFFIX: &str = ".v2.json";
/// The prompt a v2 schedule keeps in the legacy `prompt` column: a host before v2 reads it as a
/// v1 reference whose id (with `/`) it refuses, so it never runs it as a prompt.
pub const TEAM_ROUTINE_V2_PROMPT_PREFIX: &str = "team-routine:v2/";
/// Longest approval question kept (characters).
pub const MAX_APPROVAL_QUESTION_CHARS: usize = 2000;
const MAX_FILE_BYTES: usize = 128 * 1024;

/// How an approval step that is rejected or expires affects the rest of the run. `continue` does
/// not exist here: a refused approval always stops its descendants.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApprovalFailurePolicy {
    /// Stop every step that has not started.
    #[default]
    Abort,
    /// Skip only the approval's descendants; independent branches go on.
    SkipDependents,
}

/// A human-only approval step.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ApprovalStepV2 {
    pub id: String,
    /// The question shown to the person.
    pub prompt: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub depends_on: Vec<String>,
    #[serde(default)]
    pub on_failure: ApprovalFailurePolicy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

impl ApprovalStepV2 {
    /// The wait, 60 s to 7 days, 24 h when unset.
    pub fn timeout_ms(&self) -> u64 {
        self.timeout_ms
            .unwrap_or(u64::from(TEAM_ROUTINE_APPROVAL_DEFAULT_TIMEOUT_MS))
    }
}

/// One step of a v2 routine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum TeamRoutineStepV2 {
    Bot(TeamRoutineStep),
    Approval(ApprovalStepV2),
}

impl TeamRoutineStepV2 {
    pub fn id(&self) -> &str {
        match self {
            Self::Bot(step) => &step.id,
            Self::Approval(step) => &step.id,
        }
    }

    pub fn depends_on(&self) -> &[String] {
        match self {
            Self::Bot(step) => &step.depends_on,
            Self::Approval(step) => &step.depends_on,
        }
    }

    pub fn is_approval(&self) -> bool {
        matches!(self, Self::Approval(_))
    }
}

fn default_true() -> bool {
    true
}

fn default_parallel() -> usize {
    crate::team_routines::DEFAULT_TEAM_PARALLEL_STEPS
}

/// A `goat-team-routine/v2` routine.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TeamRoutineSpecV2 {
    pub format: String,
    pub id: String,
    pub name: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub schedule: StoredSchedule,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gate_script: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gate_timeout_ms: Option<u64>,
    #[serde(default = "default_parallel")]
    pub max_parallel_steps: usize,
    pub steps: Vec<TeamRoutineStepV2>,
}

impl TeamRoutineSpecV2 {
    /// Checks the v1 rules (ids, bounds, gates, acyclic) on the whole DAG, then the approval rules:
    /// at least one approval step (a routine without one is written as v1), a non-blank question
    /// of at most 2000 characters, and a wait of 60 s to 7 days. Returns the topological order.
    pub fn validate(&self) -> Result<Vec<String>, ScheduleError> {
        if self.format != TEAM_ROUTINE_V2_FORMAT {
            return Err(invalid(format!(
                "team routine format must be {TEAM_ROUTINE_V2_FORMAT}"
            )));
        }
        let mut approvals = 0usize;
        for step in &self.steps {
            if let TeamRoutineStepV2::Approval(approval) = step {
                approvals += 1;
                if approval.prompt.trim().is_empty()
                    || approval.prompt.chars().count() > MAX_APPROVAL_QUESTION_CHARS
                {
                    return Err(invalid(format!(
                        "approval step '{}' needs a question of 1..={MAX_APPROVAL_QUESTION_CHARS} characters",
                        approval.id
                    )));
                }
                let ms = approval.timeout_ms();
                if ms < u64::from(TEAM_ROUTINE_APPROVAL_MIN_TIMEOUT_MS)
                    || ms > u64::from(TEAM_ROUTINE_APPROVAL_MAX_TIMEOUT_MS)
                {
                    return Err(invalid(format!(
                        "approval step '{}' timeout must be between 60 seconds and 7 days",
                        approval.id
                    )));
                }
            }
        }
        if approvals == 0 {
            return Err(invalid(
                "a team routine without an approval step is saved as goat-team-routine/v1".into(),
            ));
        }
        self.as_v1_shape().validate()
    }

    /// The DAG as v1 steps (an approval step as a bot step with its question), for the shared
    /// identifier, bound, gate and cycle checks only. Never run.
    fn as_v1_shape(&self) -> TeamRoutineSpec {
        TeamRoutineSpec {
            id: self.id.clone(),
            name: self.name.clone(),
            enabled: self.enabled,
            schedule: self.schedule.clone(),
            gate_script: self.gate_script.clone(),
            gate_timeout_ms: self.gate_timeout_ms,
            max_parallel_steps: self.max_parallel_steps,
            steps: self
                .steps
                .iter()
                .map(|step| match step {
                    TeamRoutineStepV2::Bot(bot) => bot.clone(),
                    TeamRoutineStepV2::Approval(approval) => TeamRoutineStep {
                        id: approval.id.clone(),
                        bot_id: None,
                        prompt: approval.prompt.clone(),
                        depends_on: approval.depends_on.clone(),
                        gate_script: None,
                        gate_timeout_ms: None,
                        on_failure: StepFailurePolicy::Abort,
                        timeout_ms: None,
                    },
                })
                .collect(),
        }
    }

    /// SHA-256 of the definition's canonical JSON: what an approval receipt is bound to.
    pub fn snapshot_sha256(&self) -> Result<String, ScheduleError> {
        let bytes = serde_json::to_vec(self)
            .map_err(|e| ScheduleError::Internal(format!("encode team routine: {e}")))?;
        use sha2::Digest;
        Ok(format!("{:x}", sha2::Sha256::digest(&bytes)))
    }

    /// Every step that has `id` among its ancestors.
    pub fn descendants(&self, id: &str) -> BTreeSet<String> {
        let mut children: HashMap<&str, Vec<&str>> = HashMap::new();
        for step in &self.steps {
            for dep in step.depends_on() {
                children.entry(dep.as_str()).or_default().push(step.id());
            }
        }
        let mut out = BTreeSet::new();
        let mut stack = vec![id];
        while let Some(next) = stack.pop() {
            for &child in children.get(next).map(Vec::as_slice).unwrap_or_default() {
                if out.insert(child.to_owned()) {
                    stack.push(child);
                }
            }
        }
        out
    }

    /// Every approval step above `id`.
    pub fn approval_ancestors(&self, id: &str) -> BTreeSet<String> {
        let by_id: HashMap<&str, &TeamRoutineStepV2> =
            self.steps.iter().map(|s| (s.id(), s)).collect();
        let mut out = BTreeSet::new();
        let mut seen = BTreeSet::new();
        let mut stack: Vec<&str> = by_id
            .get(id)
            .map(|s| s.depends_on().iter().map(String::as_str).collect())
            .unwrap_or_default();
        while let Some(next) = stack.pop() {
            if !seen.insert(next) {
                continue;
            }
            if let Some(step) = by_id.get(next) {
                if step.is_approval() {
                    out.insert(next.to_owned());
                }
                stack.extend(step.depends_on().iter().map(String::as_str));
            }
        }
        out
    }
}

fn invalid(message: String) -> ScheduleError {
    ScheduleError::InvalidRequest(message)
}

/// Parses and validates a v2 definition (JSON only).
pub fn parse_team_routine_v2_str(raw: &str) -> Result<TeamRoutineSpecV2, ScheduleError> {
    if raw.len() > MAX_FILE_BYTES {
        return Err(invalid(
            "team routine definition exceeds maximum allowed size".into(),
        ));
    }
    let spec: TeamRoutineSpecV2 = serde_json::from_str(raw.trim())
        .map_err(|_| invalid("invalid goat-team-routine/v2 JSON".into()))?;
    spec.validate()?;
    Ok(spec)
}

/// `<dataDir>/team-routines-v2`.
pub fn v2_dir(data_dir: &Path) -> PathBuf {
    data_dir.join(TEAM_ROUTINE_V2_DIR)
}

/// The file name of routine `id`.
pub fn v2_file_name(id: &str) -> String {
    format!("{id}{TEAM_ROUTINE_V2_SUFFIX}")
}

/// The legacy-column prompt of a v2 schedule.
pub fn v2_schedule_prompt(id: &str) -> String {
    format!("{TEAM_ROUTINE_V2_PROMPT_PREFIX}{id}")
}

/// Reads routine `id` from the v2 folder; `NotFound` when absent.
pub fn load_team_routine_v2(data_dir: &Path, id: &str) -> Result<TeamRoutineSpecV2, ScheduleError> {
    if !crate::team_routines::is_safe_routine_id(id) {
        return Err(invalid(format!("invalid team routine reference '{id}'")));
    }
    let dir = v2_dir(data_dir);
    let raw = goat2_host_kit::durable_fs::read_confined_utf8_file(
        &dir,
        &v2_file_name(id),
        MAX_FILE_BYTES,
    )
    .map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => {
            ScheduleError::NotFound(format!("team routine '{id}' not found"))
        }
        std::io::ErrorKind::InvalidInput => {
            ScheduleError::PermissionDenied("team routine file must be a regular file".into())
        }
        _ => invalid("team routine file could not be read".into()),
    })?;
    let spec = parse_team_routine_v2_str(&raw)?;
    if spec.id != id {
        return Err(invalid(format!(
            "team routine file '{id}' declares mismatched id '{}'",
            spec.id
        )));
    }
    Ok(spec)
}

/// A saved definition: v1 when it has no approval step, else v2.
pub enum SavedDefinition {
    V1(TeamRoutineSpec),
    V2(TeamRoutineSpecV2),
}

fn step_policy(policy: TeamRoutineStepFailurePolicy) -> StepFailurePolicy {
    match policy {
        TeamRoutineStepFailurePolicy::Abort => StepFailurePolicy::Abort,
        TeamRoutineStepFailurePolicy::SkipDependents => StepFailurePolicy::SkipDependents,
        TeamRoutineStepFailurePolicy::Continue => StepFailurePolicy::Continue,
    }
}

fn bot_step(step: TeamRoutineStepInput) -> Result<TeamRoutineStep, ScheduleError> {
    if step.approval_timeout_ms.is_some() {
        return Err(invalid(format!(
            "step '{}' is not an approval step but sets approvalTimeoutMs",
            step.id
        )));
    }
    Ok(TeamRoutineStep {
        id: step.id,
        bot_id: step.bot_id,
        prompt: step.prompt,
        depends_on: step.depends_on,
        gate_script: step.gate_script,
        gate_timeout_ms: step.gate_timeout_ms.map(u64::from),
        on_failure: step_policy(step.on_failure),
        timeout_ms: step.timeout_ms.map(u64::from),
    })
}

fn approval_step(step: TeamRoutineStepInput) -> Result<ApprovalStepV2, ScheduleError> {
    if step.bot_id.is_some()
        || step.gate_script.is_some()
        || step.gate_timeout_ms.is_some()
        || step.timeout_ms.is_some()
    {
        return Err(invalid(format!(
            "approval step '{}' takes only a question, dependencies, onFailure and approvalTimeoutMs",
            step.id
        )));
    }
    let on_failure = match step.on_failure {
        TeamRoutineStepFailurePolicy::Abort => ApprovalFailurePolicy::Abort,
        TeamRoutineStepFailurePolicy::SkipDependents => ApprovalFailurePolicy::SkipDependents,
        TeamRoutineStepFailurePolicy::Continue => {
            return Err(invalid(format!(
                "approval step '{}' cannot continue after a refusal: use abort or skip_dependents",
                step.id
            )));
        }
    };
    Ok(ApprovalStepV2 {
        id: step.id,
        prompt: step.prompt,
        depends_on: step.depends_on,
        on_failure,
        timeout_ms: step.approval_timeout_ms.map(u64::from),
    })
}

/// Converts and validates an editor definition: v1 when no step is an approval, else v2.
pub fn definition_from_input(
    input: TeamRoutineDefinitionInput,
) -> Result<SavedDefinition, ScheduleError> {
    let has_approval = input
        .steps
        .iter()
        .any(|s| s.kind == TeamRoutineStepKind::Approval);
    let schedule = StoredSchedule::from(input.schedule);
    let max_parallel_steps = usize::try_from(input.max_parallel_steps).unwrap_or(usize::MAX);
    if !has_approval {
        let steps = input
            .steps
            .into_iter()
            .map(bot_step)
            .collect::<Result<Vec<_>, _>>()?;
        let spec = TeamRoutineSpec {
            id: input.id,
            name: input.name,
            enabled: input.enabled,
            schedule,
            gate_script: input.gate_script,
            gate_timeout_ms: input.gate_timeout_ms.map(u64::from),
            max_parallel_steps,
            steps,
        };
        spec.validate()?;
        return Ok(SavedDefinition::V1(spec));
    }
    let steps = input
        .steps
        .into_iter()
        .map(|step| match step.kind {
            TeamRoutineStepKind::Bot => bot_step(step).map(TeamRoutineStepV2::Bot),
            TeamRoutineStepKind::Approval => approval_step(step).map(TeamRoutineStepV2::Approval),
        })
        .collect::<Result<Vec<_>, _>>()?;
    let spec = TeamRoutineSpecV2 {
        format: TEAM_ROUTINE_V2_FORMAT.to_owned(),
        id: input.id,
        name: input.name,
        enabled: input.enabled,
        schedule,
        gate_script: input.gate_script,
        gate_timeout_ms: input.gate_timeout_ms.map(u64::from),
        max_parallel_steps,
        steps,
    };
    spec.validate()?;
    Ok(SavedDefinition::V2(spec))
}

/// The catalog view of a v2 routine (`formatVersion: 2`). The desktop catalog carries the body
/// as v1 does; phones never receive it (`list_team_routines` is desktop-only).
pub fn spec_v2_to_wire_view(
    spec: TeamRoutineSpecV2,
    source_file: Option<String>,
) -> goat2_contracts::TeamRoutineView {
    let steps = spec
        .steps
        .into_iter()
        .map(|step| match step {
            TeamRoutineStepV2::Bot(bot) => {
                let mut view = crate::team_routines::step_to_wire_view(bot);
                view.kind = None;
                view
            }
            TeamRoutineStepV2::Approval(approval) => goat2_contracts::TeamRoutineStepView {
                approval_timeout_ms: u32::try_from(approval.timeout_ms()).ok(),
                id: approval.id,
                bot_id: None,
                prompt: approval.prompt,
                depends_on: approval.depends_on,
                gate_script: None,
                gate_timeout_ms: None,
                on_failure: match approval.on_failure {
                    ApprovalFailurePolicy::Abort => TeamRoutineStepFailurePolicy::Abort,
                    ApprovalFailurePolicy::SkipDependents => {
                        TeamRoutineStepFailurePolicy::SkipDependents
                    }
                },
                timeout_ms: None,
                kind: Some(TeamRoutineStepKind::Approval),
            },
        })
        .collect();
    goat2_contracts::TeamRoutineView {
        id: spec.id,
        name: spec.name,
        enabled: spec.enabled,
        schedule: spec.schedule.into(),
        gate_script: spec.gate_script,
        gate_timeout_ms: spec.gate_timeout_ms.and_then(|ms| u32::try_from(ms).ok()),
        max_parallel_steps: u32::try_from(spec.max_parallel_steps).unwrap_or(u32::MAX),
        steps,
        source_file,
        format_version: Some(2),
    }
}
