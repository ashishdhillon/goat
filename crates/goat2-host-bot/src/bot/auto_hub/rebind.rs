//! Hub move rebind of the moved conversations' threads on other machines (B-17 G2-11).
//!
//! A conversation the Hub moves may have launched threads on other machines. Each of those machines
//! binds such a thread to the launching node, so after the move it would keep taking board wakes
//! only from the old Hub. The rebind works from committed state and exact evidence only:
//!
//! 1. The boards archive carries the old Hub's dispatch records of those threads ([captured]). The
//!    new Hub installs them under the renamed origin ([install_carried]); staging refuses a record
//!    that collides with another dispatch before the move commits ([precheck_carried]), and a ledger
//!    that cannot be saved fails the install. Until each child is rebound, a push wake the child
//!    refuses as not authorized waits without spending its attempts ([awaiting_rebind]).
//! 2. Each copy this machine exports while it owns the Hub records which dispatch records it carries,
//!    under the digest a move of that copy publishes ([note_export]), and the machine records the
//!    generation it owns. When the control state shows the next generation committed and installed on
//!    another machine, the publication's digest names the copy that moved: it builds one
//!    [RebindOriginNotice] per record that copy carried, naming the origin exactly as the destination
//!    renamed it ([super::archive::moved_thread]), and queues them durably. An adoption of the
//!    destination's own seal carries none of ours; a missed intermediate move fails closed.
//! 3. A notice is sent only while that exact operation is the installed publication; an answer or a
//!    terminal refusal removes it, an offline child is retried with backoff, and a notice whose move
//!    was superseded before it reached its child is dropped (the child stays bound to this machine
//!    and takes no wakes from the new Hub: fail closed).

use std::collections::BTreeSet;
use std::time::Duration;

use goat2_contracts::ThreadId;
use goat2_control::state::HubState;
use goat2_host_peer::framing::DispatchedThread;
use goat2_host_peer::rebind::{RebindOriginNotice, RebindOutbox, RebindOutboxEntry};
use goat2_host_peer::rpc::PeerRpcBody;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use super::archive::Mapping;
use crate::core::Host;

type ResultOf<T> = Result<T, String>;

/// One notice, from dial to answer.
const SEND_WAIT: Duration = Duration::from_secs(20);
/// Notices sent per pass, so a tick never stalls on many offline machines.
const SEND_PER_PASS: usize = 16;
/// How long the new Hub keeps a wake waiting for a child that has not been rebound yet.
const AWAIT_REBIND_MS: i64 = 24 * 60 * 60 * 1000;
/// Exports remembered: a move publishes one of the last few copies.
const MAX_EXPORTS: usize = 8;
const STATE_FILE: &str = "hub-rebind-state.json";

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn scope_of(cluster: &str) -> String {
    let digest = Sha256::digest(cluster.as_bytes());
    format!("hub:{}", &format!("{digest:x}")[..32])
}

/// A child the new Hub installed a record for and that has not been rebound yet.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Awaiting {
    node: String,
    thread: ThreadId,
    until_ms: i64,
}

/// The dispatch records one export of this machine's Hub carried, by the digest a publication of
/// that export names.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Export {
    digest: String,
    correlations: Vec<String>,
}

#[derive(Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct State {
    /// The generation this machine owned the Hub at, while it owns it.
    #[serde(default)]
    owned_generation: Option<u64>,
    #[serde(default)]
    awaiting: Vec<Awaiting>,
    #[serde(default)]
    exports: Vec<Export>,
}

/// Serializes every read-modify-write of the state file.
static STATE_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn read_state(host: &Host) -> ResultOf<State> {
    let path = host.options().data_dir.join(STATE_FILE);
    match std::fs::read(&path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "corrupt Hub rebind state".into()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(State::default()),
        Err(_) => Err("unreadable Hub rebind state".into()),
    }
}

fn with_state<T>(
    host: &Host,
    change: impl FnOnce(&mut State) -> ResultOf<(T, bool)>,
) -> ResultOf<T> {
    let _held = STATE_LOCK.lock().unwrap_or_else(|p| p.into_inner());
    let mut state = read_state(host)?;
    let (answer, changed) = change(&mut state)?;
    if changed {
        let bytes = serde_json::to_vec(&state).map_err(|_| "cannot encode Hub rebind state")?;
        let path = host.options().data_dir.join(STATE_FILE);
        goat2_host_kit::durable_fs::write_file_atomic(&path, &bytes)
            .map_err(|_| "cannot save Hub rebind state")?;
    }
    Ok(answer)
}

/// Remembers which dispatch records the export with `digest` carries.
pub(super) fn note_export(host: &Host, digest: &str, correlations: Vec<String>) -> ResultOf<()> {
    with_state(host, |state| {
        if state.exports.iter().any(|e| e.digest == digest) {
            return Ok(((), false));
        }
        state.exports.push(Export {
            digest: digest.to_owned(),
            correlations,
        });
        let excess = state.exports.len().saturating_sub(MAX_EXPORTS);
        state.exports.drain(..excess);
        Ok(((), true))
    })
}

/// The dispatch records of threads that `moved` conversations launched elsewhere.
pub(super) fn captured(host: &Host, moved: &BTreeSet<ThreadId>) -> ResultOf<Vec<Value>> {
    let svc = host.remote_dispatch();
    let state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
    let mut out: Vec<&DispatchedThread> = state
        .persisted
        .dispatched
        .values()
        .filter(|d| moved.contains(&d.origin_thread_id) && d.remote_thread_id.is_some())
        .collect();
    out.sort_by(|a, b| a.correlation_id.cmp(&b.correlation_id));
    out.into_iter()
        .map(|d| {
            serde_json::to_value(d).map_err(|_| "cannot encode Hub dispatch record".to_owned())
        })
        .collect()
}

fn parse(remote: &[Value]) -> ResultOf<Vec<DispatchedThread>> {
    remote
        .iter()
        .map(|v| {
            serde_json::from_value(v.clone()).map_err(|_| "invalid Hub dispatch record".to_owned())
        })
        .collect()
}

/// Every carried record belongs to a moved conversation, names its remote thread, and is unique.
pub(super) fn check_carried(remote: &[Value], map: &Mapping) -> ResultOf<()> {
    let mut seen = BTreeSet::new();
    for d in parse(remote)? {
        if !map.threads.contains_key(&d.origin_thread_id)
            || d.remote_thread_id.is_none()
            || d.correlation_id.is_empty()
            || !seen.insert(d.correlation_id.clone())
        {
            return Err("unscoped Hub dispatch record".into());
        }
    }
    Ok(())
}

fn renamed_records(remote: &[Value], map: &Mapping) -> ResultOf<Vec<DispatchedThread>> {
    let mut records = parse(remote)?;
    for d in &mut records {
        d.origin_thread_id = map
            .threads
            .get(&d.origin_thread_id)
            .ok_or("unscoped Hub dispatch record")?
            .clone();
    }
    Ok(records)
}

/// A record already here under a carried correlation is the same dispatch when it names the same
/// remote machine and thread (the Hub moving back, or a copy installed before): the carried one,
/// under the conversation's current name, replaces it. Anything else is a real collision.
fn same_dispatch(existing: &DispatchedThread, carried: &DispatchedThread) -> bool {
    existing.remote_peer_node_id == carried.remote_peer_node_id
        && existing.remote_thread_id == carried.remote_thread_id
}

/// Refuses a carried record whose correlation is already here for another dispatch. Staging runs
/// it, so the move is refused before it commits.
pub(super) fn precheck_carried(host: &Host, remote: &[Value], map: &Mapping) -> ResultOf<()> {
    let records = renamed_records(remote, map)?;
    let svc = host.remote_dispatch();
    let state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
    for d in &records {
        if let Some(existing) = state.persisted.dispatched.get(&d.correlation_id)
            && !same_dispatch(existing, d)
        {
            return Err("Hub dispatch record collision".into());
        }
    }
    Ok(())
}

/// Installs the carried records under the renamed origin threads (refusing a collision) and fails
/// when the ledger cannot be saved. The children wait for their rebind.
pub(super) fn install_carried(host: &Host, remote: &[Value], map: &Mapping) -> ResultOf<()> {
    if remote.is_empty() {
        return Ok(());
    }
    let records = renamed_records(remote, map)?;
    {
        let svc = host.remote_dispatch();
        let mut state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
        for d in &records {
            if let Some(existing) = state.persisted.dispatched.get(&d.correlation_id)
                && !same_dispatch(existing, d)
            {
                return Err("Hub dispatch record collision".into());
            }
        }
        // Through the ledger's own recording: the stricter ceiling and an unwatch already here stay.
        for d in &records {
            state.persisted.record_dispatch(d.clone());
        }
        svc.persist_checked(&state.persisted)
            .map_err(|_| "cannot save moved Hub dispatch records")?;
    }
    let until_ms = now_ms().saturating_add(AWAIT_REBIND_MS);
    with_state(host, |state| {
        for d in records {
            if let Some(thread) = d.remote_thread_id {
                state
                    .awaiting
                    .retain(|a| !(a.node == d.remote_peer_node_id && a.thread == thread));
                state.awaiting.push(Awaiting {
                    node: d.remote_peer_node_id,
                    thread,
                    until_ms,
                });
            }
        }
        Ok(((), true))
    })
}

/// Whether `thread` on `node` came here in a move and may not have been rebound yet.
pub(super) fn awaiting_rebind(host: &Host, node: &str, thread: &ThreadId) -> bool {
    let now = now_ms();
    read_state(host).is_ok_and(|s| {
        s.awaiting
            .iter()
            .any(|a| a.node == node && &a.thread == thread && a.until_ms > now)
    })
}

/// Forgets a child the new Hub reached (its wake was accepted), and expired entries.
pub(super) fn rebound(host: &Host, node: &str, thread: &ThreadId) {
    let now = now_ms();
    let _ = with_state(host, |state| {
        let before = state.awaiting.len();
        state
            .awaiting
            .retain(|a| a.until_ms > now && !(a.node == node && &a.thread == thread));
        Ok(((), state.awaiting.len() != before))
    });
}

/// What one tick learns about this machine's ownership.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Ownership {
    /// This machine owns the Hub at this generation: remember it.
    Owns(u64),
    /// The next generation moved this machine's conversations to another machine and is installed.
    MovedAway,
    /// A later move than the next one is published: this machine missed one; forget, fail closed.
    Missed,
    /// Nothing to do yet.
    Wait,
}

/// Pure: where this machine stands against the Hub state.
pub(super) fn ownership(hub: &HubState, me: &str, owned: Option<u64>) -> Ownership {
    if hub.owner == me {
        return Ownership::Owns(hub.generation);
    }
    let Some(owned) = owned else {
        return Ownership::Wait;
    };
    let installed = hub.publication.as_ref().is_some_and(|p| p.installed);
    match hub.generation.checked_sub(owned) {
        Some(1) if installed => Ownership::MovedAway,
        Some(n) if n > 1 => Ownership::Missed,
        _ => Ownership::Wait,
    }
}

/// One step: remember ownership, or queue the notices of the move that took it.
pub(super) fn prepare(host: &Host, hub: &HubState, me: &str, cluster: &str) -> ResultOf<()> {
    with_state(host, |state| {
        match ownership(hub, me, state.owned_generation) {
            Ownership::Wait => Ok(((), false)),
            Ownership::Owns(generation) => {
                let changed = state.owned_generation != Some(generation);
                state.owned_generation = Some(generation);
                Ok(((), changed))
            }
            Ownership::Missed => {
                tracing::warn!(
                    "Hub moved more than once while away; remote children keep their bindings"
                );
                state.owned_generation = None;
                state.exports.clear();
                Ok(((), true))
            }
            Ownership::MovedAway => {
                let p = hub.publication.as_ref().ok_or("missing Hub publication")?;
                let old_epoch = state.owned_generation.ok_or("missing Hub ownership")?;
                // Exactly what the published copy carried: an adoption of the destination's own seal,
                // or any copy this machine did not export, carries nothing of ours.
                let carried: BTreeSet<String> = state
                    .exports
                    .iter()
                    .find(|e| e.digest == p.digest)
                    .map(|e| e.correlations.iter().cloned().collect())
                    .unwrap_or_default();
                let move_ = Move {
                    cluster,
                    me,
                    old_epoch,
                    operation: &p.operation,
                    digest: &p.digest,
                };
                let entries = notices(host, hub, &move_, &carried);
                if !entries.is_empty() {
                    RebindOutbox::at(&host.options().data_dir)
                        .enqueue(entries)
                        .map_err(|e| format!("cannot queue Hub rebind notices: {e}"))?;
                }
                state.owned_generation = None;
                state.exports.clear();
                Ok(((), true))
            }
        }
    })
}

/// The published move that took this machine's Hub.
struct Move<'a> {
    cluster: &'a str,
    me: &'a str,
    old_epoch: u64,
    operation: &'a str,
    digest: &'a str,
}

fn notices(
    host: &Host,
    hub: &HubState,
    m: &Move<'_>,
    carried: &BTreeSet<String>,
) -> Vec<RebindOutboxEntry> {
    let scope = scope_of(m.cluster);
    let svc = host.remote_dispatch();
    let state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
    state
        .persisted
        .dispatched
        .values()
        .filter(|d| carried.contains(&d.correlation_id))
        .filter_map(|d| {
            let child = d.remote_thread_id.clone()?;
            let renamed = super::archive::moved_thread(m.operation, m.digest, &d.origin_thread_id);
            let notice = RebindOriginNotice::new(
                &scope,
                m.me,
                &hub.owner,
                m.old_epoch,
                hub.generation,
                child,
                &d.correlation_id,
                (d.origin_thread_id.clone(), renamed),
            );
            Some(RebindOutboxEntry {
                operation: m.operation.to_owned(),
                target_node_id: d.remote_peer_node_id.clone(),
                notice,
                attempts: 0,
                next_at_ms: 0,
            })
        })
        .collect()
}

/// Where a queued notice stands against the Hub state.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Due {
    /// Its move is the installed publication on its new Hub: send it.
    Send,
    /// Its move is published but not installed yet: keep it.
    Wait,
    /// Its move was superseded before the notice reached the child: drop it (fail closed).
    Drop,
}

/// Pure: whether `entry` may be sent now.
pub(super) fn due(entry: &RebindOutboxEntry, hub: &HubState) -> Due {
    match hub.publication.as_ref() {
        Some(p) if p.operation == entry.operation && hub.owner == entry.notice.new_hub_node_id => {
            if p.installed {
                Due::Send
            } else {
                Due::Wait
            }
        }
        _ => Due::Drop,
    }
}

/// Sends what is due (at most [SEND_PER_PASS]), and forgets the dispatch records the new Hub now
/// holds. A peer that cannot be reached is retried later; a refusal is terminal for its notice.
pub(super) async fn drain(host: &Host, hub: &HubState) {
    let outbox = RebindOutbox::at(&host.options().data_dir);
    let Ok(entries) = outbox.due(now_ms()) else {
        return;
    };
    for entry in entries.into_iter().take(SEND_PER_PASS) {
        let digest = entry.notice.digest.clone();
        match due(&entry, hub) {
            Due::Wait => continue,
            Due::Drop => {
                tracing::warn!("Hub rebind notice dropped: its move was superseded");
                let _ = outbox.remove(&digest);
                continue;
            }
            Due::Send => {}
        }
        let body = PeerRpcBody::RebindOrigin {
            notice: entry.notice.clone(),
        };
        let sent =
            super::board_wake::board_peer_rpc(host, &entry.target_node_id, body, SEND_WAIT).await;
        let done = match sent {
            Ok(_) => true,
            Err(error) if error.retryable() => {
                let _ = outbox.retry_later(&digest, now_ms());
                false
            }
            Err(error) => {
                tracing::warn!(?error, "Hub rebind notice refused");
                true
            }
        };
        if done {
            let _ = outbox.remove(&digest);
            forget(host, &entry.notice.correlation_id);
        }
    }
}

fn forget(host: &Host, correlation: &str) {
    let svc = host.remote_dispatch();
    let mut state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
    if state.persisted.dispatched.remove(correlation).is_some() {
        svc.persist_locked(&state.persisted);
    }
}

#[cfg(test)]
#[path = "rebind_tests.rs"]
mod tests;
