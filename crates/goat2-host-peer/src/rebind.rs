//! Hub move rebind of remote-board wake authority (B-17, G2-11). A thread this machine launched on
//! another machine is bound there to the launching (origin) node and thread
//! ([RemoteOriginBinding]); only that node may push a board wake to it. When a Hub move carries the
//! origin conversation to another machine, the OLD Hub tells each such child machine, with a
//! [RebindOriginNotice] over the Pen-authenticated channel, to bind the child to the new Hub and the
//! renamed origin thread. The receiver accepts it only from the node it is bound to now, for a live
//! binding with the same correlation and origin, and only for a strictly newer scope epoch; after
//! that the old Hub's wakes fail the existing origin check. Notices to a child that is offline wait in
//! a durable, bounded [RebindOutbox] on the old Hub.
//!
//! Authenticity: no portable signing key exists between peers, so the sender's identity is the Pen
//! proof of the channel (the node id this host resolved for the connection, never a frame field).
//! The notice carries a SHA-256 `digest` of its canonical fields for integrity and as its idempotency
//! key; it is not a signature.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

use goat2_contracts::ThreadId;
use goat2_host_api::{ErrorCode, SurfaceResult};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};

use crate::framing::RemoteOriginBinding;

/// Most notices the outbox keeps; a move that would need more refuses to enqueue (fails closed).
pub const MAX_REBIND_OUTBOX: usize = 4096;
const OUTBOX_FILE: &str = "remote-rebind-outbox.json";
const FIRST_RETRY_MS: i64 = 5_000;
const MAX_RETRY_MS: i64 = 15 * 60 * 1000;

/// Tells a child machine that the origin of one of its threads moved to a new Hub.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RebindOriginNotice {
    pub cluster_scope: String,
    pub old_hub_node_id: String,
    pub new_hub_node_id: String,
    pub old_hub_epoch: u64,
    pub new_hub_epoch: u64,
    /// The thread on the receiving machine.
    pub target_child_thread_id: ThreadId,
    pub correlation_id: String,
    pub old_origin_thread_id: ThreadId,
    pub new_origin_thread_id: ThreadId,
    /// SHA-256 of [RebindOriginNotice::canonical].
    pub digest: String,
}

impl RebindOriginNotice {
    /// A notice with its digest filled in.
    #[allow(clippy::too_many_arguments)] // reason: the notice is exactly this canonical tuple
    pub fn new(
        cluster_scope: &str,
        old_hub_node_id: &str,
        new_hub_node_id: &str,
        old_hub_epoch: u64,
        new_hub_epoch: u64,
        target_child_thread_id: ThreadId,
        correlation_id: &str,
        (old_origin_thread_id, new_origin_thread_id): (ThreadId, ThreadId),
    ) -> Self {
        let mut notice = Self {
            cluster_scope: cluster_scope.to_owned(),
            old_hub_node_id: old_hub_node_id.to_owned(),
            new_hub_node_id: new_hub_node_id.to_owned(),
            old_hub_epoch,
            new_hub_epoch,
            target_child_thread_id,
            correlation_id: correlation_id.to_owned(),
            old_origin_thread_id,
            new_origin_thread_id,
            digest: String::new(),
        };
        notice.digest = notice.canonical_digest();
        notice
    }

    /// The canonical form: every field but the digest, length-prefixed so no two tuples collide.
    pub fn canonical(&self) -> String {
        let parts = [
            "goat2-rebind-origin/1",
            &self.cluster_scope,
            &self.old_hub_node_id,
            &self.new_hub_node_id,
            &self.old_hub_epoch.to_string(),
            &self.new_hub_epoch.to_string(),
            self.target_child_thread_id.as_str(),
            &self.correlation_id,
            self.old_origin_thread_id.as_str(),
            self.new_origin_thread_id.as_str(),
        ];
        parts
            .iter()
            .map(|p| format!("{}:{p}", p.len()))
            .collect::<Vec<_>>()
            .join("|")
    }

    fn canonical_digest(&self) -> String {
        format!("{:x}", Sha256::digest(self.canonical().as_bytes()))
    }

    fn well_formed(&self) -> bool {
        let plain = |s: &str| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control);
        [
            self.cluster_scope.as_str(),
            &self.old_hub_node_id,
            &self.new_hub_node_id,
            self.target_child_thread_id.as_str(),
            &self.correlation_id,
            self.old_origin_thread_id.as_str(),
            self.new_origin_thread_id.as_str(),
        ]
        .iter()
        .all(|s| plain(s))
            && self.old_hub_node_id != self.new_hub_node_id
            && self.new_hub_epoch > self.old_hub_epoch
            && self.digest == self.canonical_digest()
    }
}

/// Why a notice was refused. Every refusal is terminal for that notice: resending it cannot succeed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RebindRefusal {
    /// Malformed, or the digest does not match its fields.
    Invalid,
    /// The asking machine may not dispatch here.
    NotPermitted,
    /// The asking machine is not the node the thread is bound to (or not the notice's old Hub).
    WrongSender,
    /// No live binding for that thread, or its correlation or origin differ.
    NoBinding,
    /// The binding already holds this scope epoch or a newer one.
    StaleEpoch,
}

impl RebindRefusal {
    pub fn reason(self) -> &'static str {
        match self {
            Self::Invalid => "invalid_params",
            Self::NotPermitted => "not_authorized",
            Self::WrongSender => "wrong_sender",
            Self::NoBinding => "no_binding",
            Self::StaleEpoch => "stale_epoch",
        }
    }
}

/// What a notice did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RebindOutcome {
    /// The binding now names the new Hub and origin thread.
    Applied,
    /// The binding already names them at this epoch: a resend after a lost answer.
    Replay,
}

/// Checks `notice` from the Pen-proved `sender` against `bindings` and applies it. Pure; the
/// caller persists the ledger after [RebindOutcome::Applied].
pub fn apply_rebind(
    bindings: &mut HashMap<String, RemoteOriginBinding>,
    sender: &str,
    may_dispatch: bool,
    notice: &RebindOriginNotice,
) -> Result<RebindOutcome, RebindRefusal> {
    if !notice.well_formed() {
        return Err(RebindRefusal::Invalid);
    }
    if !may_dispatch {
        return Err(RebindRefusal::NotPermitted);
    }
    let binding = bindings
        .get_mut(notice.target_child_thread_id.as_str())
        .ok_or(RebindRefusal::NoBinding)?;
    if binding.correlation_id != notice.correlation_id {
        return Err(RebindRefusal::NoBinding);
    }
    if binding.origin_peer_node_id == notice.new_hub_node_id
        && binding.origin_thread_id == notice.new_origin_thread_id
        && binding.scope_epoch == notice.new_hub_epoch
    {
        // Only the old Hub may ask even for a replay.
        return if sender == notice.old_hub_node_id {
            Ok(RebindOutcome::Replay)
        } else {
            Err(RebindRefusal::WrongSender)
        };
    }
    if sender != notice.old_hub_node_id || binding.origin_peer_node_id != sender {
        return Err(RebindRefusal::WrongSender);
    }
    if binding.origin_thread_id != notice.old_origin_thread_id {
        return Err(RebindRefusal::NoBinding);
    }
    if notice.new_hub_epoch <= binding.scope_epoch {
        return Err(RebindRefusal::StaleEpoch);
    }
    binding.origin_peer_node_id = notice.new_hub_node_id.clone();
    binding.origin_thread_id = notice.new_origin_thread_id.clone();
    binding.scope_epoch = notice.new_hub_epoch;
    Ok(RebindOutcome::Applied)
}

/// [apply_rebind] as the peer RPC answer, and whether the ledger changed.
pub fn rebind_answer(result: Result<RebindOutcome, RebindRefusal>) -> (SurfaceResult, bool) {
    match result {
        Ok(RebindOutcome::Applied) => (SurfaceResult::ok(json!({"rebound": true})), true),
        Ok(RebindOutcome::Replay) => (
            SurfaceResult::ok(json!({"rebound": true, "duplicate": true})),
            false,
        ),
        Err(refusal) => {
            let code = match refusal {
                RebindRefusal::Invalid => ErrorCode::InvalidRequest,
                RebindRefusal::NotPermitted | RebindRefusal::WrongSender => {
                    ErrorCode::PermissionDenied
                }
                RebindRefusal::NoBinding => ErrorCode::NotFound,
                RebindRefusal::StaleEpoch => ErrorCode::Conflict,
            };
            let message = "the rebind notice was refused";
            (
                SurfaceResult::err(code, refusal.reason(), message, false),
                false,
            )
        }
    }
}

/// The receiving side in one call: the peer answer and, when the notice changed the ledger, the new
/// bindings. The caller persists them before it swaps them in, so an answered rebind is durable.
pub fn receive(
    bindings: &HashMap<String, RemoteOriginBinding>,
    sender: &str,
    may_dispatch: bool,
    notice: &RebindOriginNotice,
) -> (SurfaceResult, Option<HashMap<String, RemoteOriginBinding>>) {
    let mut next = bindings.clone();
    let (answer, changed) = rebind_answer(apply_rebind(&mut next, sender, may_dispatch, notice));
    (answer, changed.then_some(next))
}

/// The receiving side over the caller's ledger `state` (held locked by the caller): applies the
/// notice to a copy of its bindings, persists the state with the copy in place and answers; when
/// the save fails the old bindings are put back and the answer is retryable.
pub fn serve<S>(
    state: &mut S,
    bindings: fn(&mut S) -> &mut HashMap<String, RemoteOriginBinding>,
    persist: impl FnOnce(&S) -> std::io::Result<()>,
    (sender, may_dispatch): (&str, bool),
    notice: &RebindOriginNotice,
) -> SurfaceResult {
    let (answer, next) = receive(bindings(state), sender, may_dispatch, notice);
    let Some(next) = next else {
        return answer;
    };
    let old = std::mem::replace(bindings(state), next);
    match persist(state) {
        Ok(()) => answer,
        Err(error) => {
            *bindings(state) = old;
            not_saved(&error)
        }
    }
}

/// The answer when the rebound ledger could not be saved: retryable, nothing changed.
pub fn not_saved(error: &std::io::Error) -> SurfaceResult {
    let _ = error; // The answer names no path; the caller logs where it can.
    SurfaceResult::err(
        ErrorCode::Unavailable,
        "not_saved",
        "the rebind could not be saved; retry",
        true,
    )
}

/// One notice waiting for its child machine.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RebindOutboxEntry {
    /// The Hub move operation it belongs to: sent only after that move committed to the new Hub,
    /// dropped when it was cancelled.
    pub operation: String,
    /// The child machine's node id.
    pub target_node_id: String,
    pub notice: RebindOriginNotice,
    pub attempts: u32,
    pub next_at_ms: i64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct OutboxFile {
    v: u32,
    /// By notice digest.
    entries: BTreeMap<String, RebindOutboxEntry>,
}

/// The old Hub's durable queue of notices for offline children (`<dataDir>/remote-rebind-outbox.json`,
/// written atomically). Survives restarts; entries leave on an answer or a terminal refusal.
#[derive(Debug, Clone)]
pub struct RebindOutbox {
    path: PathBuf,
}

impl RebindOutbox {
    pub fn at(data_dir: &Path) -> Self {
        Self {
            path: data_dir.join(OUTBOX_FILE),
        }
    }

    fn read(&self) -> std::io::Result<OutboxFile> {
        match std::fs::read(&self.path) {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(OutboxFile {
                v: 1,
                ..Default::default()
            }),
            Err(e) => Err(e),
        }
    }

    fn write(&self, file: &OutboxFile) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(file)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        goat2_host_kit::durable_fs::write_file_atomic(&self.path, &bytes)
    }

    /// Queues notices (an existing digest is kept as is). Refuses, adding nothing, when the outbox
    /// would hold more than [MAX_REBIND_OUTBOX].
    pub fn enqueue(&self, entries: Vec<RebindOutboxEntry>) -> std::io::Result<()> {
        let mut file = self.read()?;
        let fresh: Vec<_> = entries
            .into_iter()
            .filter(|e| !file.entries.contains_key(&e.notice.digest))
            .collect();
        if file.entries.len() + fresh.len() > MAX_REBIND_OUTBOX {
            return Err(std::io::Error::other("rebind outbox full"));
        }
        for entry in fresh {
            file.entries.insert(entry.notice.digest.clone(), entry);
        }
        self.write(&file)
    }

    /// Every queued notice.
    pub fn entries(&self) -> std::io::Result<Vec<RebindOutboxEntry>> {
        Ok(self.read()?.entries.into_values().collect())
    }

    /// The notices due at `now_ms`.
    pub fn due(&self, now_ms: i64) -> std::io::Result<Vec<RebindOutboxEntry>> {
        Ok(self
            .entries()?
            .into_iter()
            .filter(|e| e.next_at_ms <= now_ms)
            .collect())
    }

    /// Removes a notice (answered, refused for good, or its move was cancelled).
    pub fn remove(&self, digest: &str) -> std::io::Result<()> {
        let mut file = self.read()?;
        if file.entries.remove(digest).is_some() {
            self.write(&file)?;
        }
        Ok(())
    }

    /// Schedules the next try with doubling backoff (5 s up to 15 minutes).
    pub fn retry_later(&self, digest: &str, now_ms: i64) -> std::io::Result<()> {
        let mut file = self.read()?;
        if let Some(entry) = file.entries.get_mut(digest) {
            entry.attempts = entry.attempts.saturating_add(1);
            let wait =
                FIRST_RETRY_MS.saturating_mul(1_i64 << entry.attempts.min(16).saturating_sub(1));
            entry.next_at_ms = now_ms.saturating_add(wait.min(MAX_RETRY_MS));
            self.write(&file)?;
        }
        Ok(())
    }
}

#[cfg(test)]
#[path = "rebind_tests.rs"]
mod tests;
