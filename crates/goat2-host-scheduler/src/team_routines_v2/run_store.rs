//! Durable run records of v2 team routines (B-17): one `<dataDir>/team-routine-runs/<runId>.json`
//! per run, written atomically (`durable_fs::write_file_atomic`). Every change runs under the
//! run's own lock as a compare-and-swap on `revision`: read, check, change, `revision += 1`,
//! write. A run is the recovery record: after a crash the host resumes from it alone.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use goat2_contracts::{
    RuntimeMode, TeamRoutineApprovalDecision, TeamRoutineRunStatus, TeamRoutineRunStepStatus,
};
use goat2_host_ports::scheduled_tasks::ScheduleError;
use serde::{Deserialize, Serialize};

use super::spec::TeamRoutineSpecV2;

/// Folder of run records under the data dir.
pub const TEAM_ROUTINE_RUNS_DIR: &str = "team-routine-runs";
const RECORD_VERSION: u32 = 1;
const MAX_RECORD_BYTES: usize = 2 * 1024 * 1024;
/// Most runs kept per folder listing (newest first).
pub const MAX_LISTED_RUNS: usize = 50;

/// The positive answer a descendant of an approval needs before it may start: it names the
/// request, the definition snapshot and the step it approves.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ApprovalReceipt {
    pub decision: TeamRoutineApprovalDecision,
    pub approval_request_id: String,
    pub definition_snapshot_sha256: String,
    pub step_id: String,
    pub decided_at_ms: i64,
    pub client_request_id: String,
}

/// The approval state of an approval step.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ApprovalRecord {
    pub approval_request_id: String,
    pub question: String,
    pub requested_at_ms: i64,
    pub expires_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt: Option<ApprovalReceipt>,
}

/// One step of a run.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StepRecord {
    pub step_id: String,
    pub status: TeamRoutineRunStepStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bot_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    /// The redacted prompt the step was sent (upstream outputs included), at most 16 KiB.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rendered_prompt_or_inputs: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gate_output_redacted: Option<String>,
    /// The redacted reply, at most 16 KiB.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_redacted: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval: Option<ApprovalRecord>,
}

impl StepRecord {
    pub fn pending(step_id: &str) -> Self {
        Self {
            step_id: step_id.to_owned(),
            status: TeamRoutineRunStepStatus::Pending,
            bot_id: None,
            thread_id: None,
            rendered_prompt_or_inputs: None,
            gate_output_redacted: None,
            output_redacted: None,
            reason: None,
            approval: None,
        }
    }
}

/// The routine-level gate of a run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RoutineGate {
    /// No routine gate, or it passed.
    Passed,
    /// Committed before the gate script runs; a crash here fails the run closed.
    Running,
}

/// What a repeated `decide_team_routine_approval` must match to replay.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DecisionReceipt {
    pub request_sha256: String,
    pub revision_after: u64,
}

/// A durable v2 run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RunRecord {
    pub v: u32,
    pub run_id: String,
    pub firing_id: String,
    pub routine_id: String,
    /// The schedule that fired it (deleting that schedule cancels its waiting runs).
    pub task_id: String,
    pub definition_version: u32,
    pub definition_snapshot_sha256: String,
    /// The definition as it was when the run started: the run never reads the file again.
    pub definition: TeamRoutineSpecV2,
    pub caller_runtime_ceiling: RuntimeMode,
    pub cwd: String,
    pub run_nonce: String,
    pub revision: u64,
    pub status: TeamRoutineRunStatus,
    pub gate: RoutineGate,
    pub started_at_ms: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at_ms: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gate_output_redacted: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub steps: Vec<StepRecord>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub decisions: BTreeMap<String, DecisionReceipt>,
}

impl RunRecord {
    pub fn step(&self, id: &str) -> Option<&StepRecord> {
        self.steps.iter().find(|s| s.step_id == id)
    }

    pub fn step_mut(&mut self, id: &str) -> Option<&mut StepRecord> {
        self.steps.iter_mut().find(|s| s.step_id == id)
    }
}

/// A new run of `definition` (every step pending, revision 0).
#[allow(clippy::too_many_arguments)] // reason: a run record binds firing, schedule, ceiling and folder together
pub fn new_run(
    run_id: String,
    firing_id: &str,
    task_id: &str,
    definition: TeamRoutineSpecV2,
    caller_runtime_ceiling: RuntimeMode,
    cwd: &Path,
    now_ms: i64,
    gate_output_redacted: Option<String>,
) -> Result<RunRecord, ScheduleError> {
    let definition_snapshot_sha256 = definition.snapshot_sha256()?;
    let steps = definition
        .steps
        .iter()
        .map(|s| StepRecord::pending(s.id()))
        .collect();
    Ok(RunRecord {
        v: RECORD_VERSION,
        run_id,
        firing_id: firing_id.to_owned(),
        routine_id: definition.id.clone(),
        task_id: task_id.to_owned(),
        definition_version: 2,
        definition_snapshot_sha256,
        definition,
        caller_runtime_ceiling,
        cwd: cwd.to_string_lossy().into_owned(),
        run_nonce: uuid::Uuid::new_v4().simple().to_string(),
        revision: 0,
        status: TeamRoutineRunStatus::Running,
        gate: RoutineGate::Passed,
        started_at_ms: now_ms,
        finished_at_ms: None,
        gate_output_redacted,
        error: None,
        steps,
        decisions: BTreeMap::new(),
    })
}

/// A change a commit makes, or the reason it makes none.
pub enum Commit<T> {
    /// Write the changed record (revision + 1) and answer `T`.
    Write(T),
    /// Change nothing on disk and answer `T` (an idempotent replay, or nothing to do).
    Keep(T),
}

fn locks() -> &'static Mutex<HashMap<PathBuf, Arc<Mutex<()>>>> {
    static LOCKS: OnceLock<Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>> = OnceLock::new();
    LOCKS.get_or_init(Default::default)
}

fn run_lock(path: &Path) -> Arc<Mutex<()>> {
    let mut map = locks().lock().unwrap_or_else(|p| p.into_inner());
    map.entry(path.to_path_buf()).or_default().clone()
}

/// Run ids are `trr_` and 32 hex digits; nothing else names a file here.
pub fn is_run_id(id: &str) -> bool {
    id.strip_prefix("trr_")
        .is_some_and(|hex| hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// A fresh run id.
pub fn fresh_run_id() -> String {
    format!("trr_{}", uuid::Uuid::new_v4().simple())
}

/// The run id of one firing of one schedule: a replayed firing (a webhook delivery retried, a
/// restart mid-dispatch) finds its run instead of starting a second one.
pub fn run_id_for(task_id: &str, firing_id: &str) -> String {
    use sha2::Digest;
    let digest = sha2::Sha256::digest(format!("{task_id}\0{firing_id}").as_bytes());
    format!("trr_{}", &format!("{digest:x}")[..32])
}

/// The run records of one data dir.
#[derive(Clone)]
pub struct RunStore {
    dir: PathBuf,
}

impl RunStore {
    pub fn new(data_dir: &Path) -> Self {
        Self {
            dir: data_dir.join(TEAM_ROUTINE_RUNS_DIR),
        }
    }

    fn path(&self, run_id: &str) -> Result<PathBuf, ScheduleError> {
        if !is_run_id(run_id) {
            return Err(ScheduleError::NotFound(format!("run '{run_id}' not found")));
        }
        Ok(self.dir.join(format!("{run_id}.json")))
    }

    fn read(&self, run_id: &str) -> Result<RunRecord, ScheduleError> {
        let raw = goat2_host_kit::durable_fs::read_confined_utf8_file(
            &self.dir,
            &format!("{run_id}.json"),
            MAX_RECORD_BYTES,
        )
        .map_err(|e| match e.kind() {
            std::io::ErrorKind::NotFound => {
                ScheduleError::NotFound(format!("run '{run_id}' not found"))
            }
            _ => ScheduleError::Internal(format!("read run record: {e}")),
        })?;
        serde_json::from_str(&raw)
            .map_err(|e| ScheduleError::Internal(format!("decode run record: {e}")))
    }

    fn write(&self, record: &RunRecord) -> Result<(), ScheduleError> {
        let path = self.path(&record.run_id)?;
        let bytes = serde_json::to_vec_pretty(record)
            .map_err(|e| ScheduleError::Internal(format!("encode run record: {e}")))?;
        goat2_host_kit::durable_fs::write_file_atomic(&path, &bytes)
            .map_err(|e| ScheduleError::Internal(format!("write run record: {e}")))
    }

    /// Stores a new run; a conflict when the id is taken.
    pub fn create(&self, record: &RunRecord) -> Result<(), ScheduleError> {
        let path = self.path(&record.run_id)?;
        if !goat2_host_kit::durable_fs::ensure_regular_dir_nofollow(&self.dir)
            .map_err(|e| ScheduleError::Internal(format!("inspect runs dir: {e}")))?
        {
            std::fs::create_dir_all(&self.dir)
                .map_err(|e| ScheduleError::Internal(format!("create runs dir: {e}")))?;
        }
        let lock = run_lock(&path);
        let _held = lock.lock().unwrap_or_else(|p| p.into_inner());
        if path.exists() {
            return Err(ScheduleError::Conflict(format!(
                "run '{}' already exists",
                record.run_id
            )));
        }
        self.write(record)
    }

    /// The run as stored.
    pub fn load(&self, run_id: &str) -> Result<RunRecord, ScheduleError> {
        let path = self.path(run_id)?;
        let lock = run_lock(&path);
        let _held = lock.lock().unwrap_or_else(|p| p.into_inner());
        self.read(run_id)
    }

    /// Runs `change` on the stored run under its lock. On [Commit::Write] the record's revision
    /// goes up by one and it is written before the answer returns; on an error or [Commit::Keep]
    /// nothing is written.
    pub fn commit<T>(
        &self,
        run_id: &str,
        change: impl FnOnce(&mut RunRecord) -> Result<Commit<T>, ScheduleError>,
    ) -> Result<(T, RunRecord), ScheduleError> {
        let path = self.path(run_id)?;
        let lock = run_lock(&path);
        let _held = lock.lock().unwrap_or_else(|p| p.into_inner());
        let mut record = self.read(run_id)?;
        let before = record.revision;
        match change(&mut record)? {
            Commit::Keep(answer) => {
                let stored = self.read(run_id)?;
                Ok((answer, stored))
            }
            Commit::Write(answer) => {
                record.revision = before + 1;
                self.write(&record)?;
                Ok((answer, record))
            }
        }
    }

    /// Every stored run id (unordered); a missing folder is empty.
    pub fn run_ids(&self) -> Result<Vec<String>, ScheduleError> {
        if !goat2_host_kit::durable_fs::ensure_regular_dir_nofollow(&self.dir)
            .map_err(|e| ScheduleError::Internal(format!("inspect runs dir: {e}")))?
        {
            return Ok(Vec::new());
        }
        let entries = std::fs::read_dir(&self.dir)
            .map_err(|e| ScheduleError::Internal(format!("read runs dir: {e}")))?;
        Ok(entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter_map(|name| name.strip_suffix(".json").map(str::to_owned))
            .filter(|id| is_run_id(id))
            .collect())
    }

    /// Every readable run, newest first. An unreadable record is skipped (and logged).
    pub fn list(&self) -> Result<Vec<RunRecord>, ScheduleError> {
        let mut runs: Vec<RunRecord> = self
            .run_ids()?
            .into_iter()
            .filter_map(|id| match self.load(&id) {
                Ok(run) => Some(run),
                Err(error) => {
                    tracing::warn!(%error, "team routine run record skipped");
                    None
                }
            })
            .collect();
        runs.sort_by(|a, b| {
            b.started_at_ms
                .cmp(&a.started_at_ms)
                .then_with(|| b.run_id.cmp(&a.run_id))
        });
        Ok(runs)
    }
}
