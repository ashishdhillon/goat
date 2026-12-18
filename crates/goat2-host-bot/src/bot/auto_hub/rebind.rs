//! Hub move rebind of the moved conversations' threads on other machines (B-17 G2-11).
//!
//! A conversation the Hub moves may have launched threads on other machines. Each of those machines
//! binds such a thread to the launching node, so after the move it would keep taking board wakes
//! only from the old Hub. Three steps fix that:
//!
//! 1. The boards archive carries the old Hub's dispatch records of those threads ([captured]) and
//!    the new Hub installs them under the renamed origin ([install_carried]), so it verifies their
//!    board calls.
//! 2. While a move is prepared, the old Hub (the transfer's `source`) queues one
//!    [RebindOriginNotice] per such thread in its durable outbox ([prepare]), naming the new Hub,
//!    the renamed origin thread (`local("thr", operation, old)`, as the destination names it) and
//!    the scope epochs (the transfer generation and the generation the commit sets).
//! 3. Only after that same operation committed and installed on the target does it send them
//!    ([drain]); an answer or a terminal refusal removes a notice, an offline machine is retried
//!    with backoff, and a cancelled move drops its notices. The old Hub then forgets the records.

use std::collections::BTreeSet;
use std::time::Duration;

use goat2_contracts::ThreadId;
use goat2_control::state::HubState;
use goat2_host_peer::framing::DispatchedThread;
use goat2_host_peer::rebind::{RebindOriginNotice, RebindOutbox, RebindOutboxEntry};
use goat2_host_peer::rpc::PeerRpcBody;
use serde_json::Value;
use sha2::{Digest, Sha256};

use super::archive::Mapping;
use crate::core::Host;

type ResultOf<T> = Result<T, String>;

/// One notice, from dial to answer.
const SEND_WAIT: Duration = Duration::from_secs(20);
/// Notices sent per pass, so a tick never stalls on many offline machines.
const SEND_PER_PASS: usize = 16;

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn scope_of(cluster: &str) -> String {
    let digest = Sha256::digest(cluster.as_bytes());
    format!("hub:{}", &format!("{digest:x}")[..32])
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

/// Installs the carried records under the renamed origin threads (an existing record with the same
/// correlation stays as it is).
pub(super) fn install_carried(host: &Host, remote: &[Value], map: &Mapping) -> ResultOf<()> {
    if remote.is_empty() {
        return Ok(());
    }
    let records = parse(remote)?;
    let svc = host.remote_dispatch();
    let mut state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
    for mut d in records {
        let renamed = map
            .threads
            .get(&d.origin_thread_id)
            .ok_or("unscoped Hub dispatch record")?;
        d.origin_thread_id = renamed.clone();
        state
            .persisted
            .dispatched
            .entry(d.correlation_id.clone())
            .or_insert(d);
    }
    svc.persist_locked(&state.persisted);
    Ok(())
}

/// The notices this machine owes for move `transfer` when it is its source: one per thread a bot
/// conversation launched elsewhere. Queued durably; nothing is sent yet.
pub(super) fn prepare(host: &Host, hub: &HubState, me: &str, cluster: &str) -> ResultOf<()> {
    let Some(t) = hub
        .transfer
        .as_ref()
        .filter(|t| t.source == me && t.target != me)
    else {
        return Ok(());
    };
    let new_epoch = t
        .generation
        .checked_add(1)
        .ok_or("Hub generation overflow")?;
    let scope = scope_of(cluster);
    let entries: Vec<RebindOutboxEntry> = {
        let svc = host.remote_dispatch();
        let state = svc.state.lock().unwrap_or_else(|p| p.into_inner());
        state
            .persisted
            .dispatched
            .values()
            .filter(|d| {
                host.store()
                    .card(&d.origin_thread_id)
                    .is_some_and(|c| c.bot_id.is_some())
            })
            .filter_map(|d| {
                let child = d.remote_thread_id.clone()?;
                let renamed = ThreadId::new(super::archive::local(
                    "thr",
                    &t.operation,
                    d.origin_thread_id.as_str(),
                ));
                let notice = RebindOriginNotice::new(
                    &scope,
                    me,
                    &t.target,
                    t.generation,
                    new_epoch,
                    child,
                    &d.correlation_id,
                    (d.origin_thread_id.clone(), renamed),
                );
                Some(RebindOutboxEntry {
                    operation: t.operation.clone(),
                    target_node_id: d.remote_peer_node_id.clone(),
                    notice,
                    attempts: 0,
                    next_at_ms: 0,
                })
            })
            .collect()
    };
    if entries.is_empty() {
        return Ok(());
    }
    RebindOutbox::at(&host.options().data_dir)
        .enqueue(entries)
        .map_err(|e| format!("cannot queue Hub rebind notices: {e}"))
}

/// Where a queued notice stands against the Hub state.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Due {
    /// Its move committed and installed on its new Hub: send it.
    Send,
    /// Its move is still in flight: keep it.
    Wait,
    /// Its move was cancelled or superseded: drop it.
    Drop,
}

/// Pure: whether `entry` may be sent now.
pub(super) fn due(entry: &RebindOutboxEntry, hub: &HubState, me: &str) -> Due {
    let published = hub
        .publication
        .as_ref()
        .is_some_and(|p| p.operation == entry.operation);
    if published {
        let installed = hub.publication.as_ref().is_some_and(|p| p.installed);
        return if installed && hub.owner == entry.notice.new_hub_node_id {
            Due::Send
        } else {
            Due::Wait
        };
    }
    let in_flight = hub
        .transfer
        .as_ref()
        .is_some_and(|t| t.operation == entry.operation);
    if in_flight {
        Due::Wait
    } else if hub.generation >= entry.notice.new_hub_epoch && hub.owner != me {
        // It committed and a later move already replaced its publication: the thread still
        // belongs to that move's Hub first.
        Due::Send
    } else {
        // Cancelled: the generation never reached the one the commit would have set.
        Due::Drop
    }
}

/// Sends what is due (at most [SEND_PER_PASS]), and forgets the dispatch records the new Hub now
/// holds. A peer that cannot be reached is retried later; a refusal is terminal for its notice.
pub(super) async fn drain(host: &Host, hub: &HubState, me: &str) {
    let outbox = RebindOutbox::at(&host.options().data_dir);
    let Ok(entries) = outbox.due(now_ms()) else {
        return;
    };
    for entry in entries.into_iter().take(SEND_PER_PASS) {
        let digest = entry.notice.digest.clone();
        match due(&entry, hub, me) {
            Due::Wait => continue,
            Due::Drop => {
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
