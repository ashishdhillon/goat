//! Serving board frames from a Pen-proved peer (Board W2 C05, `board/1`): calls of a thread this host
//! launched there ([serve_board_call]), wakes of a thread it launched here ([receive_push_wake]) and a
//! Hub move's rebind of such a thread to the new Hub (B-17 G2-11).

use super::*;
use crate::bot::capabilities::board_partition;
use goat2_host_peer::board_wake::receive_push_wake;
use goat2_host_peer::rpc::remote_partition;
use goat2_host_peer::rpc::{board_dispatch, launched_by, not_a_board_frame};
use goat2_host_ports::board::{RemoteBoardMembershipOperation, RemoteBoardPolicyEvidence};

pub(super) async fn receive(
    host: &Host,
    peer: &Peer,
    access: Option<&Arc<PeerAccess>>,
    body: PeerRpcBody,
) -> SurfaceResult {
    let may = |cap| access.is_some_and(|a| a.peer_may(&peer.node_id, cap));
    let svc = host.inner.mesh.remote_dispatch();
    let ledger = || svc.state.lock().unwrap_or_else(|p| p.into_inner());
    let (node, dispatch) = (&peer.node_id, may(PeerCapability::RemoteDispatch));
    match body {
        PeerRpcBody::BoardCall {
            caller_thread_id: t,
            call,
        } => {
            let owner = call.board_id().owner_thread_id();
            let record = owner.as_ref().and_then(|owner| {
                board_dispatch(ledger().persisted.dispatched.values(), node, owner, &t).cloned()
            });
            let (launched, full) = (record.is_some(), may(PeerCapability::ControlThreads));
            let owner_card = owner
                .clone()
                .and_then(|thread| host.inner.store.card(&thread));
            let evidence = RemoteBoardPolicyEvidence::from_dispatch(
                record.as_ref(),
                owner_card.as_ref().map(|card| &card.id),
                owner_card.as_ref().map(|card| &card.engine.runtime_mode),
            );
            let operation = RemoteBoardMembershipOperation::for_call(&call, dispatch && launched);
            let owner = owner_card.as_ref().map(|card| card.id.clone()).or(owner);
            let child = t.clone();
            let prepare = owner.map(|owner| {
                let parts = (remote_partition(full), board_partition(host, &owner));
                host.board()
                    .prepare_remote_call((owner, child), parts, evidence, operation)
            });
            let bot = call
                .board_id()
                .owner_thread_id()
                .and_then(|thread| host.inner.store.card(&thread)?.bot_id);
            let hub_write = bot.map(|_| host.bot_runtime().begin_bot_write(host));
            let checks = (dispatch, launched, full);
            serve_board_call(host, host.board(), t, call, checks, hub_write, prepare).await
        }
        PeerRpcBody::BoardPushWake { wake } => {
            let thread = wake.thread_id.clone();
            let bound = dispatch
                && launched_by(ledger().persisted.origin_bindings.values(), node, &thread)
                && host.inner.store.card(&thread).is_some();
            let now = chrono::Utc::now().timestamp_millis().max(0) as u64;
            let deliver = |client_request_id: String, text: String| async move {
                let prior = host.input_with_key(&thread, &client_request_id).await;
                if prior.map_err(|e| *e)?.is_some() {
                    return Ok(true);
                }
                let input = NewInput::system(text, client_request_id);
                let sent = crate::core::commands::ask(host, &thread, |tx| Msg::Wake(input, tx));
                sent.await.map(|_| false).map_err(|r| {
                    SurfaceResult::err(ErrorCode::Unavailable, "not_delivered", r.message, true)
                })
            };
            receive_push_wake(&host.inner.opts.data_dir, wake, bound, now, deliver).await
        }
        PeerRpcBody::RebindOrigin { notice } => {
            let state = &mut ledger().persisted;
            let persist = |s: &PersistedState| svc.persist_checked(s);
            let peer = (node.as_str(), dispatch);
            goat2_host_peer::rebind::serve(
                state,
                |s| &mut s.origin_bindings,
                persist,
                peer,
                &notice,
            )
        }
        _ => not_a_board_frame(),
    }
}
