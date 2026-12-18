//! Wire contracts for `goat-team-routine/v2` (B-17): a team routine whose DAG may hold a human-only
//! `approval` step, the durable runs those routines start, and the 7-day trash of deleted
//! definitions. A routine without an approval step is still written and sent as v1, so a host
//! before v2 reads every routine it can run; a v2 routine lives in its own folder and schedule
//! column that such a host never reads (host status [crate::TEAM_ROUTINES_V2_CAPABILITY]).

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use ts_rs::TS;

/// Host status capability: this host reads, runs and decides `goat-team-routine/v2` routines.
pub const TEAM_ROUTINES_V2_CAPABILITY: &str = "teamRoutinesV2";

/// Prefix of every workflow approval request id: `wfapr_<runId>_<stepId>`. Only
/// `decide_team_routine_approval` from a person at a local desktop answers such a request; every
/// other answer path (agent `decision.answer`, `resolve_request`, chat shortcuts, automatic
/// review and standing grants) refuses it.
pub const WORKFLOW_APPROVAL_ID_PREFIX: &str = "wfapr_";

/// Whether `id` names a workflow approval (see [WORKFLOW_APPROVAL_ID_PREFIX]). Leading
/// whitespace and letter case never hide the prefix.
pub fn is_workflow_approval_id(id: &str) -> bool {
    id.trim_start()
        .get(..WORKFLOW_APPROVAL_ID_PREFIX.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(WORKFLOW_APPROVAL_ID_PREFIX))
}

/// The approval request id of step `step_id` in run `run_id`.
pub fn workflow_approval_id(run_id: &str, step_id: &str) -> String {
    format!("{WORKFLOW_APPROVAL_ID_PREFIX}{run_id}_{step_id}")
}

/// Minimum, default and maximum time an approval step waits for a person (60 s, 24 h, 7 days).
pub const TEAM_ROUTINE_APPROVAL_MIN_TIMEOUT_MS: u32 = 60_000;
pub const TEAM_ROUTINE_APPROVAL_DEFAULT_TIMEOUT_MS: u32 = 86_400_000;
pub const TEAM_ROUTINE_APPROVAL_MAX_TIMEOUT_MS: u32 = 604_800_000;
/// How long a deleted routine definition or schedule stays restorable (7 days).
pub const TEAM_ROUTINE_TRASH_RETENTION_MS: i64 = 7 * 24 * 60 * 60 * 1000;

/// The kind of one step. Omitted on the wire for a bot step (every v1 step).
#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, TS, JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum TeamRoutineStepKind {
    #[default]
    Bot,
    Approval,
}

/// A person's answer to an approval step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum TeamRoutineApprovalDecision {
    Approved,
    Rejected,
}

/// Where one step of a run is. `waiting_approval` and `failed` are the only states a client
/// marks with an accent; everything else stays quiet.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum TeamRoutineRunStepStatus {
    Pending,
    GateRunning,
    Running,
    WaitingApproval,
    Succeeded,
    GateSkipped,
    DependencySkipped,
    ApprovalRejected,
    ApprovalExpired,
    Failed,
}

impl TeamRoutineRunStepStatus {
    /// Whether the step will not change again.
    pub fn is_terminal(self) -> bool {
        !matches!(
            self,
            Self::Pending | Self::GateRunning | Self::Running | Self::WaitingApproval
        )
    }
}

/// Where a whole run is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum TeamRoutineRunStatus {
    Running,
    WaitingApproval,
    Succeeded,
    GateSkipped,
    Failed,
    Cancelled,
}

impl TeamRoutineRunStatus {
    /// Whether the run will not change again.
    pub fn is_terminal(self) -> bool {
        !matches!(self, Self::Running | Self::WaitingApproval)
    }
}

/// The pending approval of a step a person can answer. Carries no step prompt beyond its
/// redacted question.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineApprovalView {
    pub approval_request_id: String,
    /// What the routine asks the person, redacted and at most 2000 characters.
    pub question: String,
    pub requested_at_ms: i64,
    pub expires_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub decision: Option<TeamRoutineApprovalDecision>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub decided_at_ms: Option<i64>,
}

/// One step of a run as any client sees it: no gate script, prompt body, local path or raw
/// output crosses the wire.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineRunStepSummaryView {
    pub step_id: String,
    #[serde(default, skip_serializing_if = "is_bot")]
    #[ts(as = "Option<TeamRoutineStepKind>", optional)]
    pub kind: TeamRoutineStepKind,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub depends_on: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub bot_id: Option<String>,
    pub status: TeamRoutineRunStepStatus,
    /// A short, redacted reason for a failed or skipped step.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub approval: Option<TeamRoutineApprovalView>,
}

fn is_bot(kind: &TeamRoutineStepKind) -> bool {
    *kind == TeamRoutineStepKind::Bot
}

/// One run of a v2 routine, redacted for every client (desktop, phone and web alike).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineRunSummaryView {
    pub run_id: String,
    pub routine_id: String,
    pub routine_name: String,
    pub status: TeamRoutineRunStatus,
    /// Increases by one on every committed change; `decide_team_routine_approval` names the
    /// revision it saw.
    #[ts(type = "number")]
    pub revision: u64,
    pub started_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub finished_at_ms: Option<i64>,
    pub steps: Vec<TeamRoutineRunStepSummaryView>,
}

/// Result of `list_team_routine_runs`: newest first, at most 50.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineRunsListResult {
    pub runs: Vec<TeamRoutineRunSummaryView>,
}

/// One step of a routine being saved. A bot step carries `botId` (omitted: the main bot),
/// `prompt` and the optional gate; an approval step carries `prompt` as the question shown to
/// the person, an optional `approvalTimeoutMs` and never a bot or gate.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TeamRoutineStepInput {
    #[schemars(length(min = 1, max = 64))]
    pub id: String,
    #[serde(default, skip_serializing_if = "is_bot")]
    #[ts(as = "Option<TeamRoutineStepKind>", optional)]
    pub kind: TeamRoutineStepKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub bot_id: Option<String>,
    #[schemars(length(min = 1, max = 20000))]
    pub prompt: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub depends_on: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub gate_script: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub gate_timeout_ms: Option<u32>,
    pub on_failure: crate::TeamRoutineStepFailurePolicy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub timeout_ms: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub approval_timeout_ms: Option<u32>,
}

/// A routine definition the person saves from the visual editor. The host writes it as v1 when
/// it has no approval step and as v2 otherwise.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TeamRoutineDefinitionInput {
    #[schemars(length(min = 1, max = 64))]
    pub id: String,
    #[schemars(length(min = 1, max = 160))]
    pub name: String,
    pub enabled: bool,
    pub schedule: crate::ScheduledTaskSchedule,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub gate_script: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[ts(optional)]
    pub gate_timeout_ms: Option<u32>,
    pub max_parallel_steps: u32,
    #[schemars(length(min = 1, max = 16))]
    pub steps: Vec<TeamRoutineStepInput>,
}

/// Result of `save_team_routine`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineSaveResult {
    pub routine_id: String,
    /// 1 or 2: the format the host wrote.
    pub format_version: u32,
}

/// Result of `delete_team_routine`: the definition moved to the trash for 7 days.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineDeleteReceipt {
    pub receipt_id: String,
    pub routine_id: String,
    pub expires_at_ms: i64,
    /// Waiting runs of this routine that the delete cancelled (their approvals fail closed).
    pub cancelled_runs: u32,
}

/// Result of `restore_team_routine`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TeamRoutineRestoreResult {
    pub routine_id: String,
    pub format_version: u32,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn workflow_approval_ids_are_recognised_whatever_their_case_or_padding() {
        assert!(is_workflow_approval_id("wfapr_run1_review"));
        assert!(is_workflow_approval_id("  WFAPR_run1_review"));
        assert!(is_workflow_approval_id(&workflow_approval_id("r", "s")));
        assert!(!is_workflow_approval_id("req_wfapr_1"));
        assert!(!is_workflow_approval_id("wfap"));
    }

    #[test]
    fn step_input_refuses_unknown_fields() {
        let raw = r#"{"id":"a","prompt":"p","onFailure":"abort","approved":true}"#;
        assert!(serde_json::from_str::<TeamRoutineStepInput>(raw).is_err());
        let ok = r#"{"id":"a","kind":"approval","prompt":"Ship?","onFailure":"abort"}"#;
        let step: TeamRoutineStepInput = serde_json::from_str(ok).expect("approval step parses");
        assert_eq!(step.kind, TeamRoutineStepKind::Approval);
    }
}
