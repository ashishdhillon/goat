//! Serving a `board_call` from another machine (Board W2 C05, `board/1`): the checks of
//! [goat2_host_peer::rpc::admit_board_call], then the call on this host's board service as the
//! calling thread. The host passes what it knows of the Pen-proved asker; nothing in the frame is
//! trusted for identity.

use std::future::Future;

use goat2_contracts::{BoardErrorCode, BoardMembersInput, ThreadId};
use goat2_host_api::{ErrorCode, SurfaceResult};
use goat2_host_peer::rpc::{BoardPeerCall, admit_board_call, board_call_answer};

use crate::board::{
    BoardCaller, BoardError, BoardJoinDecision, BoardService, BoardServiceResult, BoardTool,
    HostBoardRuntime, MembershipGuard, dispatch_tool, lock_membership,
};

/// Runs `call` for `caller` when the asker may dispatch here and this host launched `caller` on it.
/// `enrol` prepares membership and returns its guard, decision, and owner partition. It runs once
/// the call is admitted and under Hub write admission when needed. Its refusal stops the board call.
///
/// `hub_write` is the Hub's write admission when the board belongs to a Hub bot: a write on such a
/// board is a Hub write, so it runs under that admission (which marks the Hub's copy to replicate),
/// and is refused, retryable, while the admission is closed (a Hub move's cutover, or a machine that
/// handed its bots on). Reads never wait for it.
pub async fn serve_board_call<G>(
    host: &dyn crate::api::WsHost,
    service: &HostBoardRuntime,
    caller: ThreadId,
    call: BoardPeerCall,
    (may_dispatch, launched, full_peer): (bool, bool, bool),
    hub_write: Option<impl Future<Output = Result<G, String>>>,
    enrol: Option<
        impl Future<
            Output = (
                MembershipGuard,
                BoardServiceResult<BoardJoinDecision>,
                goat2_contracts::BoardTrustPartition,
            ),
        >,
    >,
) -> SurfaceResult {
    let writes = call.writes();
    let membership_call = matches!(call, BoardPeerCall::Join(_) | BoardPeerCall::Leave(_));
    let membership_board = call.board_id().clone();
    let post_board = matches!(call, BoardPeerCall::Post(_)).then(|| call.board_id().clone());
    let hub_board = hub_write.is_some();
    let (caller, partition, path, args) =
        match admit_board_call(caller, call, may_dispatch, launched, full_peer) {
            Ok(admitted) => admitted,
            Err(refusal) => return *refusal,
        };
    let Some(tool) = BoardTool::from_path(path) else {
        return SurfaceResult::err(ErrorCode::InvalidRequest, "invalid_params", path, false);
    };
    let _write = match hub_write {
        Some(admit) if writes => match admit.await {
            Ok(guard) => Some(guard),
            Err(reason) => {
                let message = format!("This board's Hub takes no writes now ({reason}); retry");
                return SurfaceResult::err(ErrorCode::Unavailable, "board_frozen", message, true);
            }
        },
        _ => None,
    };
    let caller_thread = caller.clone();
    let caller = BoardCaller::thread(caller, partition);
    let mut decision = BoardJoinDecision::AlreadyMember;
    let mut owner_partition = partition;
    let membership = if let Some(enrol) = enrol
        && (!hub_board || _write.is_some())
    {
        let active = !membership_call
            && match service
                .has_active_member(membership_board, caller_thread)
                .await
            {
                Ok(active) => active,
                Err(error) => return board_call_answer(Err(*error.body)),
            };
        if active {
            None
        } else {
            let (guard, prepared, owner) = enrol.await;
            owner_partition = owner;
            match prepared {
                Ok(found) => decision = found,
                Err(error) => return board_call_answer(Err(*error.body)),
            }
            Some(guard)
        }
    } else if membership_call {
        Some(lock_membership().await)
    } else {
        None
    };
    let mut result = if tool == BoardTool::Members {
        crate::board::live_members(
            host,
            service.service().as_ref(),
            &caller,
            args,
            partition == goat2_contracts::BoardTrustPartition::External,
        )
        .await
    } else if tool == BoardTool::Join {
        let Some(membership) = membership.as_ref() else {
            return board_call_answer(Err(
                BoardError::Io("missing membership guard".into()).to_body()
            ));
        };
        let input = match serde_json::from_value::<goat2_contracts::BoardJoinInput>(args) {
            Ok(input) => input,
            Err(error) => {
                return board_call_answer(Err(BoardError::InvalidInput(format!(
                    "board.join: {error}"
                ))
                .to_body()));
            }
        };
        let create = if decision == BoardJoinDecision::CreateAndEnrol
            || decision == BoardJoinDecision::CreateAndJoin
        {
            input.board_id.owner_thread_id().map(|owner| {
                (
                    owner,
                    owner_partition,
                    crate::board::BoardEffectiveWakePolicy::for_new_board(None),
                )
            })
        } else {
            None
        };
        match service
            .join_member(membership, &caller, input, create)
            .await
        {
            Ok(result) => match serde_json::to_value(result) {
                Ok(value) => Ok(value),
                Err(error) => Err(BoardError::Io(error.to_string()).into()),
            },
            Err(error) => Err(error),
        }
    } else if tool == BoardTool::Leave {
        let Some(membership) = membership.as_ref() else {
            return board_call_answer(Err(
                BoardError::Io("missing membership guard".into()).to_body()
            ));
        };
        let input = match serde_json::from_value::<goat2_contracts::BoardLeaveInput>(args) {
            Ok(input) => input,
            Err(error) => {
                return board_call_answer(Err(BoardError::InvalidInput(format!(
                    "board.leave: {error}"
                ))
                .to_body()));
            }
        };
        match service.leave_member(membership, &caller, input).await {
            Ok(result) => match serde_json::to_value(result) {
                Ok(value) => Ok(value),
                Err(error) => Err(BoardError::Io(error.to_string()).into()),
            },
            Err(error) => Err(error),
        }
    } else {
        dispatch_tool(service.service().as_ref(), &caller, tool, args).await
    };
    // As in local MCP, a replay error carries no sequence to check against the join.
    // Only an uninterrupted full-history membership may see the original event id.
    if let (Some(board_id), Err(error)) = (post_board, &mut result)
        && matches!(
            error.code(),
            BoardErrorCode::IdempotencyConflict | BoardErrorCode::EventCompacted
        )
    {
        let input = BoardMembersInput {
            board_id,
            include_inactive: false,
        };
        let full_history = service
            .service()
            .members(&caller, input)
            .await
            .is_ok_and(|roster| {
                roster.members.iter().any(|member| {
                    Some(&member.thread_key) == caller.thread_key()
                        && member.active
                        && member.joined_at_seq <= 1
                        && member.membership_generation == 1
                })
            });
        if !full_history {
            if error.code() == BoardErrorCode::EventCompacted {
                *error = BoardError::HistoryBlocked.into();
            } else {
                error.body.event_id = None;
            }
        }
    }
    board_call_answer(result.map_err(|error| *error.body))
}
