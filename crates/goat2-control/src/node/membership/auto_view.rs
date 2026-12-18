//! Shared state view, durable intent, and standby-pin helpers for automatic Raft membership.
use super::*;
use crate::state::HubTransfer;
use openraft::type_config::alias::{CommittedLeaderIdOf, LogIdOf};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub(super) const INTENT_KEY: &str = "control/auto-membership";
/// Replicated desired-state key holding machine IDs explicitly demoted to non-voting standby.
/// Automatic voter promotion skips every machine listed here until it is explicitly promoted.
pub const VOTER_STANDBY_KEY: &str = "control/voter-standby";

pub(super) type Voters = BTreeSet<NodeId>;
pub(super) type Bindings = BTreeMap<NodeId, BasicNode>;
pub(super) type Messages = BTreeMap<MachineId, String>;
pub(super) type Leader = CommittedLeaderIdOf<TypeConfig>;
pub(super) type LogId = LogIdOf<TypeConfig>;

pub(super) fn refused(reason: impl fmt::Display) -> ProposeError {
    ProposeError::NotConfirmed(reason.to_string())
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Intent {
    pub(super) base: LogId,
    pub(super) old: Voters,
    pub(super) new: Voters,
    pub(super) nodes: Bindings,
    pub(super) replacement: Option<HubTransfer>,
}

pub(super) struct View {
    pub(super) leader: Leader,
    pub(super) log: LogId,
    pub(super) sets: Vec<Voters>,
    pub(super) nodes: Bindings,
    pub(super) generation: Option<u64>,
    pub(super) pending: Option<Intent>,
    pub(super) transfer: Option<HubTransfer>,
}

impl View {
    pub(super) fn validate(&self, target: &Voters, allow_shrink: bool) -> Result<(), ProposeError> {
        if !matches!(target.len(), 1 | 3 | 5) {
            return Err(ProposeError::VoterCount(target.len()));
        }
        if !allow_shrink && target.len() < self.sets[0].len() {
            return Err(refused("automatic voter shrink is prohibited"));
        }
        if !target.iter().all(|id| self.nodes.contains_key(id)) {
            return Err(refused("voter must already be admitted"));
        }
        Ok(())
    }

    pub(super) fn joint(&self) -> Result<&Intent, ProposeError> {
        self.pending
            .as_ref()
            .filter(|_| self.sets.len() == 2)
            .ok_or_else(|| refused("joint entry not applied"))
    }

    // Never trust fields supplied by a remote caller. Reconstruct the complete expected
    // message from local applied state. The coordinator authenticates the transport identity.
    // Growth and Hub-transfer replacements require durable acks from incoming voters; explicit
    // shrinks and non-transfer swaps require durable acks from every voter in `intent.new` so
    // the resulting quorum is provably live and persisted before leaving joint consensus.
    pub(super) fn messages(
        &self,
        lineage: &LineageId,
        kind: &str,
    ) -> Result<Messages, ProposeError> {
        let intent = self.joint()?;
        let ack_ids: Vec<NodeId> =
            if intent.old.is_subset(&intent.new) || intent.replacement.is_some() {
                intent.new.difference(&intent.old).copied().collect()
            } else {
                intent.new.iter().copied().collect()
            };
        ack_ids
            .into_iter()
            .map(|id| {
                let node = self
                    .nodes
                    .get(&id)
                    .ok_or_else(|| refused("voter binding missing"))?;
                let message = serde_json::to_string(&(
                    kind,
                    lineage,
                    self.leader,
                    self.generation,
                    self.log,
                    intent,
                    id,
                ))
                .map_err(refused)?;
                Ok((node.addr.clone(), message))
            })
            .collect()
    }
}

/// Reads machine IDs explicitly demoted to non-voting standby from replicated desired state.
pub fn voter_standby_machines(state: &ControlState) -> BTreeSet<String> {
    let Some(desired) = state.desired.get(VOTER_STANDBY_KEY) else {
        return BTreeSet::new();
    };
    serde_json::from_str::<BTreeSet<String>>(&desired.spec_json).unwrap_or_default()
}

/// Serializes the standby-pinned machine ID set for `Command::DesiredSet`.
pub fn encode_voter_standby_machines(machines: &BTreeSet<String>) -> Result<String, ProposeError> {
    serde_json::to_string(machines).map_err(refused)
}
