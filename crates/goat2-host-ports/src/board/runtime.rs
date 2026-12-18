//! [HostBoardRuntime]: the host's board, opened once per host over its threads folder. It owns the
//! file store, the [BoardService] the MCP router and WebSocket handlers call, the [BoardEffectHub]
//! committed changes fan out through, and the attachment admission over the owner threads' files.
//! Opening it touches nothing on disk; a board folder appears only when a board is created.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use goat2_board::store::{BoardStore, FileBoardStore};
use goat2_board::{
    AuthenticatedPrincipal, BoardEffectiveWakePolicy, BoardError, BoardResult, Clock, SystemClock,
};
use goat2_contracts::{
    BoardId, BoardJoinInput, BoardJoinResult, BoardLeaveInput, BoardLeaveResult, BoardMembersInput,
    BoardSummary, BoardTrustPartition, ThreadId,
};

use super::{
    AttachmentBlobIndex, BoardCaller, BoardEffectHub, BoardEffects, BoardJoinDecision,
    BoardJoinPolicyInput, BoardService, BoardServiceResult, MembershipGuard,
    RemoteBoardMembershipOperation, RemoteBoardPolicyEvidence, StoreBoardService,
    ThreadBlobAttachments, evaluate_board_join_policy,
};

/// The host's board store, service, effect hub and attachment admission.
pub struct HostBoardRuntime {
    threads_root: PathBuf,
    service: Arc<StoreBoardService<FileBoardStore>>,
    effects: Arc<BoardEffectHub>,
}

impl HostBoardRuntime {
    /// The runtime over `threads_root` (`<data dir>/threads`, the thread store's folder), on the
    /// system clock; attachments resolve through `attachments` (the host's upload records). Creates
    /// nothing.
    pub fn open(
        threads_root: PathBuf,
        attachments: Arc<dyn AttachmentBlobIndex>,
    ) -> BoardResult<Self> {
        Self::open_with_clock(threads_root, attachments, Arc::new(SystemClock))
    }

    /// [Self::open] on another clock (tests).
    pub fn open_with_clock(
        threads_root: PathBuf,
        attachments: Arc<dyn AttachmentBlobIndex>,
        clock: Arc<dyn Clock>,
    ) -> BoardResult<Self> {
        let store = Arc::new(FileBoardStore::open(threads_root.clone(), clock)?);
        let effects = Arc::new(BoardEffectHub::new());
        let attachments = Arc::new(ThreadBlobAttachments::new(
            threads_root.clone(),
            attachments,
        ));
        let service = Arc::new(StoreBoardService::new(store, attachments, effects.clone()));
        Ok(Self {
            threads_root,
            service,
            effects,
        })
    }

    /// The folder boards live under (`<threads root>/<owner>/board/`).
    pub fn threads_root(&self) -> &Path {
        &self.threads_root
    }

    /// The file store, for host work the port does not cover (membership of spawned children,
    /// pending deliveries and wakes, waiter expiry). Its calls block on disk: from async code run
    /// them through [Self::with_store].
    pub fn store(&self) -> &Arc<FileBoardStore> {
        self.service.store()
    }

    /// The typed board service.
    pub fn service(&self) -> &Arc<StoreBoardService<FileBoardStore>> {
        &self.service
    }

    /// The board service as the port trait object.
    pub fn service_dyn(&self) -> Arc<dyn BoardService> {
        self.service.clone()
    }

    /// The hub committed posts and tombstones fan out through; host listeners register here.
    pub fn effects(&self) -> &Arc<BoardEffectHub> {
        &self.effects
    }

    /// Runs a store operation on the blocking pool, with errors as the wire reports them.
    pub async fn with_store<T, F>(&self, op: F) -> BoardServiceResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&FileBoardStore) -> BoardResult<T> + Send + 'static,
    {
        self.service.run(op).await
    }

    /// Reconcile just the board whose alarm fired. Pen waiters have no local actor
    /// and their push wake expires at this same deadline. Local inputs stay owed
    /// until confirmed, including across a transient refusal or a crash.
    pub async fn due_wakes(
        &self,
        board: BoardId,
        threads: Arc<dyn crate::store::ThreadStore>,
        recover: bool,
    ) -> BoardServiceResult<Vec<goat2_board::BoardWake>> {
        let key = board.clone();
        let (local, next) = self
            .with_store(move |store| {
                let (wakes, next) = store.deadline_wakes(&key)?;
                let mut local = Vec::new();
                for wake in wakes {
                    if threads.card(&wake.thread).is_some() {
                        local.push(wake);
                    } else {
                        store.confirm_wake(&wake)?;
                    }
                }
                if recover {
                    let due: std::collections::HashSet<_> =
                        local.iter().map(|w| w.request_id.clone()).collect();
                    local.extend(store.owed_wakes(&key)?.into_iter().filter(|wake| {
                        !due.contains(&wake.request_id) && threads.card(&wake.thread).is_some()
                    }));
                }
                Ok((local, next))
            })
            .await?;
        if let Some(at) = next {
            self.effects.waiter_parked(&board, at);
        }
        if !local.is_empty() {
            let now = crate::thread_rules::now_ms().max(0) as u64;
            self.effects.waiter_parked(&board, now + 5_000);
        }
        Ok(local)
    }

    /// Creates the owner thread's board (or returns the one it has) with the wake policy chosen for
    /// this run. The policy is stored with the board when it is first created and kept after that.
    pub async fn create_board(
        &self,
        owner: ThreadId,
        partition: BoardTrustPartition,
        wake: BoardEffectiveWakePolicy,
    ) -> BoardServiceResult<BoardSummary> {
        self.with_store(move |store| store.create_board(&owner, partition, wake))
            .await
    }

    /// [Self::create_board] under the host-wide membership guard.
    pub async fn create_board_with_membership(
        &self,
        membership: &MembershipGuard,
        owner: ThreadId,
        partition: BoardTrustPartition,
        wake: BoardEffectiveWakePolicy,
    ) -> BoardServiceResult<BoardSummary> {
        let membership = membership.clone();
        self.with_store(move |store| {
            let _membership = membership;
            store.create_board(&owner, partition, wake)
        })
        .await
    }

    /// Joins under the guard, creating an absent board only after input and policy admission.
    pub async fn join_member(
        &self,
        membership: &MembershipGuard,
        caller: &BoardCaller,
        input: BoardJoinInput,
        create: Option<(ThreadId, BoardTrustPartition, BoardEffectiveWakePolicy)>,
    ) -> BoardServiceResult<BoardJoinResult> {
        let membership = membership.clone();
        let caller = caller.clone();
        self.with_store(move |store| {
            let _membership = membership;
            if let Some((owner, partition, wake)) = create {
                if let Some(member) = caller_partition(&caller) {
                    goat2_board::validate::validate_new_board_join(member, &input)?;
                    // Refused before the board exists, so a refused join leaves nothing behind.
                    goat2_board::trust::check_join_partition(partition, member)?;
                }
                store.create_board(&owner, partition, wake)?;
            }
            store.join(&caller, &input)
        })
        .await
    }

    /// Leaves under the host-wide membership guard.
    pub async fn leave_member(
        &self,
        membership: &MembershipGuard,
        caller: &BoardCaller,
        input: BoardLeaveInput,
    ) -> BoardServiceResult<BoardLeaveResult> {
        let membership = membership.clone();
        let caller = caller.clone();
        self.with_store(move |store| {
            let _membership = membership;
            store.leave(&caller, &input)
        })
        .await
    }

    /// Whether implicit enrolment can be skipped for an already-active remote member.
    pub async fn has_active_member(
        &self,
        board: BoardId,
        child: ThreadId,
    ) -> BoardServiceResult<bool> {
        self.with_store(move |store| {
            let input = BoardMembersInput {
                board_id: board,
                include_inactive: false,
            };
            match store.members(&AuthenticatedPrincipal::System, &input) {
                Ok(roster) => Ok(roster
                    .members
                    .iter()
                    .any(|member| member.thread_key == child)),
                Err(BoardError::NotFound) => Ok(false),
                Err(error) => Err(error),
            }
        })
        .await
    }

    /// A thread this host launched on another machine (`child`, acting in `child_partition`) uses
    /// the board of the thread that launched it (`owner`, in `owner_partition`): like a local
    /// child it is enrolled once, and the board is created when the owner has none yet. A child that
    /// was a member and left is not enrolled again (the store refuses; it joins explicitly), and one
    /// in another partition than the board is refused by the store.
    pub async fn enrol_remote_child(
        &self,
        membership: &MembershipGuard,
        owner: ThreadId,
        child: ThreadId,
        (child_partition, owner_partition): (BoardTrustPartition, BoardTrustPartition),
        evidence: RemoteBoardPolicyEvidence,
    ) -> BoardServiceResult<()> {
        self.prepare_remote_membership(
            membership,
            owner,
            child,
            (child_partition, owner_partition),
            evidence,
            RemoteBoardMembershipOperation::Enrol,
        )
        .await
        .map(drop)
    }

    /// Applies remote evidence and roster facts before any membership mutation.
    /// The remote side of a `board_call` (G2-10) under one host-wide membership lock: the
    /// operation's admission, or no change when there is none. Answers the held lock (kept while the
    /// call runs), the decision and the owner's partition.
    pub async fn prepare_remote_call(
        &self,
        (owner, child): (ThreadId, ThreadId),
        parts: (BoardTrustPartition, BoardTrustPartition),
        evidence: RemoteBoardPolicyEvidence,
        operation: Option<RemoteBoardMembershipOperation>,
    ) -> (
        MembershipGuard,
        BoardServiceResult<BoardJoinDecision>,
        BoardTrustPartition,
    ) {
        let membership = super::lock_membership().await;
        let result = match operation {
            Some(op) => {
                self.prepare_remote_membership(&membership, owner, child, parts, evidence, op)
                    .await
            }
            None => Ok(BoardJoinDecision::AlreadyMember),
        };
        (membership, result, parts.1)
    }

    pub async fn prepare_remote_membership(
        &self,
        membership: &MembershipGuard,
        owner: ThreadId,
        child: ThreadId,
        (child_partition, owner_partition): (BoardTrustPartition, BoardTrustPartition),
        evidence: RemoteBoardPolicyEvidence,
        operation: RemoteBoardMembershipOperation,
    ) -> BoardServiceResult<BoardJoinDecision> {
        let membership = membership.clone();
        self.with_store(move |store| {
            let _membership = membership;
            let board_id = BoardId::for_owner(&owner);
            let roster = BoardMembersInput {
                board_id: board_id.clone(),
                include_inactive: true,
            };
            let (board_exists, already_member) =
                match store.members(&AuthenticatedPrincipal::System, &roster) {
                    Ok(found) => (
                        true,
                        found
                            .members
                            .iter()
                            .any(|member| member.thread_key == child),
                    ),
                    Err(BoardError::NotFound) => (false, false),
                    Err(error) => return Err(error),
                };
            let direct = evidence.verified_launch_origin_is_owner == Some(true);
            let decision = evaluate_board_join_policy(&BoardJoinPolicyInput {
                is_direct_child: direct,
                in_owner_tree: direct,
                partitions_equal: child_partition == owner_partition,
                history_ok: true,
                board_exists,
                already_member,
                verified_launch_origin_is_owner: evidence.verified_launch_origin_is_owner,
                ceiling_ok: evidence.ceiling_ok,
                remote: true,
                ..Default::default()
            });
            if let BoardJoinDecision::Refuse(refusal) = decision {
                return Err(refusal.into());
            }
            if operation == RemoteBoardMembershipOperation::Enrol {
                match decision {
                    BoardJoinDecision::AlreadyMember => {}
                    BoardJoinDecision::Enrol => {
                        store.add_child(&board_id, &child, child_partition)?;
                    }
                    BoardJoinDecision::CreateAndEnrol => {
                        // Refuse before anything is written: a board must not be left behind.
                        goat2_board::trust::check_join_partition(owner_partition, child_partition)?;
                        let wake = BoardEffectiveWakePolicy::for_new_board(None);
                        store.create_board(&owner, owner_partition, wake)?;
                        store.add_child(&board_id, &child, child_partition)?;
                    }
                    _ => return Err(BoardError::Io("invalid remote enrolment decision".into())),
                }
            }
            Ok(decision)
        })
        .await
    }

    /// Writes every open board's snapshot (clean shutdown). The journal is already durable, so a
    /// host that stops without this only replays the journal on the next open.
    pub fn flush(&self) -> BoardResult<()> {
        self.store().flush()
    }
}

fn caller_partition(caller: &BoardCaller) -> Option<BoardTrustPartition> {
    match caller {
        AuthenticatedPrincipal::Thread { partition, .. } => Some(*partition),
        _ => None,
    }
}
