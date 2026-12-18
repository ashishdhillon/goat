//! One host-wide membership lock and the pure policy every local and remote join path applies.

use std::sync::{Arc, LazyLock};

use goat2_contracts::{RuntimeMode, ThreadId};
use goat2_host_peer::framing::DispatchedThread;

use super::BoardError;

static MEMBERSHIP: LazyLock<Arc<tokio::sync::Mutex<()>>> =
    LazyLock::new(|| Arc::new(tokio::sync::Mutex::const_new(())));

/// An owned membership guard. Store closures clone it so cancellation cannot release it early.
#[derive(Clone)]
pub struct MembershipGuard {
    _guard: Arc<tokio::sync::OwnedMutexGuard<()>>,
}

/// Serializes membership preparation and mutation across MCP, peer, and WebSocket entry paths.
pub async fn lock_membership() -> MembershipGuard {
    MembershipGuard {
        _guard: Arc::new(MEMBERSHIP.clone().lock_owned().await),
    }
}

/// Verified launch and ceiling facts resolved by the receiving host.
#[derive(Debug, Clone, Copy, Default)]
pub struct RemoteBoardPolicyEvidence {
    pub verified_launch_origin_is_owner: Option<bool>,
    pub ceiling_ok: Option<bool>,
}

impl RemoteBoardPolicyEvidence {
    pub fn from_dispatch(
        record: Option<&DispatchedThread>,
        owner: Option<(&ThreadId, &RuntimeMode)>,
    ) -> Self {
        let (owner, owner_mode) = (owner.map(|o| o.0), owner.map(|o| o.1));
        Self {
            verified_launch_origin_is_owner: record
                .map(|record| Some(&record.origin_thread_id) == owner),
            ceiling_ok: record
                .and_then(|record| record.caller_runtime_ceiling.as_ref())
                .map(|ceiling| {
                    owner_mode.is_some_and(|mode| {
                        !crate::core::cross_thread::runtime_mode_exceeds(mode, ceiling)
                    })
                }),
        }
    }
}

/// The remote membership operation being prepared.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteBoardMembershipOperation {
    Enrol,
    Join,
    Leave,
}

impl RemoteBoardMembershipOperation {
    /// What a remote `board_call` asks of the membership: nothing unless the asker may dispatch
    /// here and this host launched the caller on it (`admitted`).
    pub fn for_call(call: &goat2_host_peer::rpc::BoardPeerCall, admitted: bool) -> Option<Self> {
        use goat2_host_peer::rpc::BoardPeerCall;
        match call {
            _ if !admitted => None,
            BoardPeerCall::Join(_) => Some(Self::Join),
            BoardPeerCall::Leave(_) => Some(Self::Leave),
            _ => Some(Self::Enrol),
        }
    }
}

/// Facts the caller resolved before asking for a membership decision.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BoardJoinPolicyInput {
    pub is_owner: bool,
    pub is_direct_child: bool,
    pub in_owner_tree: bool,
    pub partitions_equal: bool,
    pub mode_exceeds: bool,
    pub history_ok: bool,
    pub board_exists: bool,
    pub already_member: bool,
    pub verified_launch_origin_is_owner: Option<bool>,
    pub ceiling_ok: Option<bool>,
    pub remote: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoardJoinDecision {
    AlreadyMember,
    Enrol,
    CreateAndEnrol,
    Join,
    CreateAndJoin,
    Refuse(BoardJoinRefusal),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BoardJoinRefusal {
    UnverifiedLaunchOrigin,
    MissingRuntimeCeiling,
    RuntimeCeilingExceeded,
    NotDirectChild,
    NotInOwnerTree,
    HistoryBlocked,
    RuntimeModeExceeded,
    CrossPartition,
}

impl BoardJoinRefusal {
    pub fn message(self) -> &'static str {
        match self {
            Self::UnverifiedLaunchOrigin => {
                "the calling thread was not launched by this board's owner"
            }
            Self::MissingRuntimeCeiling => "the dispatch record has no caller runtime ceiling",
            Self::RuntimeCeilingExceeded | Self::RuntimeModeExceeded => {
                "the board's owner runs in a higher runtime mode than the calling thread"
            }
            Self::NotDirectChild => {
                "only a direct child of the board's owner can change remote membership"
            }
            Self::NotInOwnerTree => {
                "only a thread placed under the board's owner can join its board"
            }
            Self::HistoryBlocked => "the calling thread cannot read the board owner's history",
            Self::CrossPartition => {
                "the calling thread is in another trust partition than this board"
            }
        }
    }
}

impl From<BoardJoinRefusal> for BoardError {
    fn from(refusal: BoardJoinRefusal) -> Self {
        BoardError::Forbidden(refusal.message().to_owned())
    }
}

/// Decides membership before any board or roster write. Missing remote evidence is never inferred.
pub fn evaluate_board_join_policy(input: &BoardJoinPolicyInput) -> BoardJoinDecision {
    if input.remote {
        if input.verified_launch_origin_is_owner != Some(true) {
            return BoardJoinDecision::Refuse(BoardJoinRefusal::UnverifiedLaunchOrigin);
        }
        match input.ceiling_ok {
            None => return BoardJoinDecision::Refuse(BoardJoinRefusal::MissingRuntimeCeiling),
            Some(false) => {
                return BoardJoinDecision::Refuse(BoardJoinRefusal::RuntimeCeilingExceeded);
            }
            Some(true) => {}
        }
        if !input.is_direct_child {
            return BoardJoinDecision::Refuse(BoardJoinRefusal::NotDirectChild);
        }
    }
    if input.already_member {
        return BoardJoinDecision::AlreadyMember;
    }
    if input.is_owner || input.is_direct_child {
        if !input.remote && !input.partitions_equal {
            return BoardJoinDecision::Refuse(BoardJoinRefusal::CrossPartition);
        }
        return if input.board_exists {
            BoardJoinDecision::Enrol
        } else {
            BoardJoinDecision::CreateAndEnrol
        };
    }
    if !input.in_owner_tree {
        return BoardJoinDecision::Refuse(BoardJoinRefusal::NotInOwnerTree);
    }
    if !input.history_ok {
        return BoardJoinDecision::Refuse(BoardJoinRefusal::HistoryBlocked);
    }
    if input.mode_exceeds {
        return BoardJoinDecision::Refuse(BoardJoinRefusal::RuntimeModeExceeded);
    }
    if !input.partitions_equal {
        return BoardJoinDecision::Refuse(BoardJoinRefusal::CrossPartition);
    }
    if input.board_exists {
        BoardJoinDecision::Join
    } else {
        BoardJoinDecision::CreateAndJoin
    }
}

#[cfg(test)]
mod tests {
    use super::{
        BoardJoinDecision, BoardJoinPolicyInput, BoardJoinRefusal, DispatchedThread, RuntimeMode,
        ThreadId, evaluate_board_join_policy,
    };

    fn local_join() -> BoardJoinPolicyInput {
        BoardJoinPolicyInput {
            in_owner_tree: true,
            partitions_equal: true,
            history_ok: true,
            board_exists: true,
            ..Default::default()
        }
    }

    fn remote_child() -> BoardJoinPolicyInput {
        BoardJoinPolicyInput {
            is_direct_child: true,
            in_owner_tree: true,
            partitions_equal: true,
            history_ok: true,
            board_exists: true,
            verified_launch_origin_is_owner: Some(true),
            ceiling_ok: Some(true),
            remote: true,
            ..Default::default()
        }
    }

    #[test]
    fn local_decisions_cover_owner_child_and_explicit_join() {
        let owner = BoardJoinPolicyInput {
            is_owner: true,
            already_member: true,
            ..local_join()
        };
        assert_eq!(
            evaluate_board_join_policy(&owner),
            BoardJoinDecision::AlreadyMember
        );
        assert_eq!(
            evaluate_board_join_policy(&BoardJoinPolicyInput {
                board_exists: false,
                already_member: false,
                ..owner
            }),
            BoardJoinDecision::CreateAndEnrol
        );
        assert_eq!(
            evaluate_board_join_policy(&BoardJoinPolicyInput {
                is_direct_child: true,
                ..local_join()
            }),
            BoardJoinDecision::Enrol
        );
        assert_eq!(
            evaluate_board_join_policy(&local_join()),
            BoardJoinDecision::Join
        );
        assert_eq!(
            evaluate_board_join_policy(&BoardJoinPolicyInput {
                board_exists: false,
                ..local_join()
            }),
            BoardJoinDecision::CreateAndJoin
        );
    }

    #[test]
    fn existing_membership_is_idempotent_but_remote_evidence_still_matters() {
        let member = BoardJoinPolicyInput {
            already_member: true,
            ..remote_child()
        };
        assert_eq!(
            evaluate_board_join_policy(&member),
            BoardJoinDecision::AlreadyMember
        );
        assert_eq!(
            evaluate_board_join_policy(&BoardJoinPolicyInput {
                ceiling_ok: None,
                ..member
            }),
            BoardJoinDecision::Refuse(BoardJoinRefusal::MissingRuntimeCeiling)
        );
    }

    #[test]
    fn every_local_refusal_precedes_creation() {
        for (input, refusal) in [
            (
                BoardJoinPolicyInput {
                    in_owner_tree: false,
                    ..local_join()
                },
                BoardJoinRefusal::NotInOwnerTree,
            ),
            (
                BoardJoinPolicyInput {
                    history_ok: false,
                    ..local_join()
                },
                BoardJoinRefusal::HistoryBlocked,
            ),
            (
                BoardJoinPolicyInput {
                    mode_exceeds: true,
                    ..local_join()
                },
                BoardJoinRefusal::RuntimeModeExceeded,
            ),
            (
                BoardJoinPolicyInput {
                    partitions_equal: false,
                    ..local_join()
                },
                BoardJoinRefusal::CrossPartition,
            ),
        ] {
            assert_eq!(
                evaluate_board_join_policy(&BoardJoinPolicyInput {
                    board_exists: false,
                    ..input
                }),
                BoardJoinDecision::Refuse(refusal)
            );
        }
        assert_eq!(
            evaluate_board_join_policy(&BoardJoinPolicyInput {
                is_direct_child: true,
                partitions_equal: false,
                board_exists: false,
                ..local_join()
            }),
            BoardJoinDecision::Refuse(BoardJoinRefusal::CrossPartition)
        );
    }

    #[test]
    fn remote_decisions_fail_closed_without_complete_evidence() {
        for (input, refusal) in [
            (
                BoardJoinPolicyInput {
                    verified_launch_origin_is_owner: None,
                    ..remote_child()
                },
                BoardJoinRefusal::UnverifiedLaunchOrigin,
            ),
            (
                BoardJoinPolicyInput {
                    verified_launch_origin_is_owner: Some(false),
                    ..remote_child()
                },
                BoardJoinRefusal::UnverifiedLaunchOrigin,
            ),
            (
                BoardJoinPolicyInput {
                    ceiling_ok: None,
                    ..remote_child()
                },
                BoardJoinRefusal::MissingRuntimeCeiling,
            ),
            (
                BoardJoinPolicyInput {
                    ceiling_ok: Some(false),
                    ..remote_child()
                },
                BoardJoinRefusal::RuntimeCeilingExceeded,
            ),
            (
                BoardJoinPolicyInput {
                    is_direct_child: false,
                    ..remote_child()
                },
                BoardJoinRefusal::NotDirectChild,
            ),
        ] {
            assert_eq!(
                evaluate_board_join_policy(&input),
                BoardJoinDecision::Refuse(refusal)
            );
        }
        assert_eq!(
            evaluate_board_join_policy(&BoardJoinPolicyInput {
                board_exists: false,
                partitions_equal: false,
                ..remote_child()
            }),
            BoardJoinDecision::CreateAndEnrol,
            "a restricted remote child keeps its external partition"
        );
    }

    #[test]
    fn dispatch_evidence_compares_caller_ceiling_against_owner_mode() {
        let record = DispatchedThread {
            correlation_id: "corr".into(),
            origin_thread_id: ThreadId::new("thr_owner"),
            remote_peer_node_id: "peer".into(),
            remote_peer_name: "peer".into(),
            remote_thread_id: Some(ThreadId::new("thr_child")),
            remote_device_id: None,
            work_kind: goat2_host_peer::rpc::RemoteWorkKind::Launch,
            notify_on_completion: false,
            report_delivery: goat2_host_api::ReportDeliveryMode::Wake,
            created_at: "2026-12-18T00:00:00Z".into(),
            caller_runtime_ceiling: Some(RuntimeMode::FullAccess),
        };
        let owner = Some(ThreadId::new("thr_owner"));
        let evidence = super::RemoteBoardPolicyEvidence::from_dispatch(
            Some(&record),
            owner.as_ref().map(|o| (o, &RuntimeMode::ApprovalRequired)),
        );
        assert_eq!(evidence.verified_launch_origin_is_owner, Some(true));
        assert_eq!(evidence.ceiling_ok, Some(false));
        let evidence = super::RemoteBoardPolicyEvidence::from_dispatch(
            Some(&record),
            owner.as_ref().map(|o| (o, &RuntimeMode::FullAccess)),
        );
        assert_eq!(evidence.ceiling_ok, Some(true));
        let legacy = DispatchedThread {
            caller_runtime_ceiling: None,
            ..record
        };
        let evidence = super::RemoteBoardPolicyEvidence::from_dispatch(
            Some(&legacy),
            owner.as_ref().map(|o| (o, &RuntimeMode::FullAccess)),
        );
        assert_eq!(evidence.ceiling_ok, None);
    }
}
