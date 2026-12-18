use std::path::Path;

use goat2_host_core::gateway::store::GatewayStore;
use goat2_host_ports::scheduled_tasks::webhook_transfer::rollback_imported_webhook_task;

use super::{
    NodeSigner, PeerKeys, TransferError, TransferJournal, TransferJournalState,
    WebhookRelayControl, finish_activation,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecoveryIssue {
    pub transfer_id: String,
    pub error: TransferError,
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct RecoveryReport {
    pub activated: usize,
    pub rolled_back: usize,
    pub deferred: usize,
    pub issues: Vec<RecoveryIssue>,
}

pub(super) fn recover_with(
    data_dir: &Path,
    gateway: &GatewayStore,
    relay: &dyn WebhookRelayControl,
    signer: &dyn NodeSigner,
    keys: &dyn PeerKeys,
    now_ms: u64,
) -> Result<RecoveryReport, TransferError> {
    let mut report = RecoveryReport::default();
    for journal in TransferJournal::list(data_dir)? {
        let id = journal.transfer_id.clone();
        let result = recover_one(data_dir, gateway, relay, signer, keys, now_ms, journal);
        match result {
            Ok(RecoveryOutcome::Activated) => report.activated += 1,
            Ok(RecoveryOutcome::RolledBack) => report.rolled_back += 1,
            Ok(RecoveryOutcome::Deferred) => report.deferred += 1,
            Ok(RecoveryOutcome::Terminal) => {}
            Err(error) => {
                report.deferred += 1;
                report.issues.push(RecoveryIssue {
                    transfer_id: id,
                    error,
                });
            }
        }
    }
    Ok(report)
}

enum RecoveryOutcome {
    Activated,
    RolledBack,
    Deferred,
    Terminal,
}

#[allow(clippy::too_many_arguments)] // -- injected Stage 1 ports, no shared owner struct yet
fn recover_one(
    data_dir: &Path,
    gateway: &GatewayStore,
    relay: &dyn WebhookRelayControl,
    signer: &dyn NodeSigner,
    keys: &dyn PeerKeys,
    now_ms: u64,
    journal: TransferJournal,
) -> Result<RecoveryOutcome, TransferError> {
    match journal.state {
        TransferJournalState::Activated | TransferJournalState::RolledBack => {
            return Ok(RecoveryOutcome::Terminal);
        }
        // The relay cannot have activated before gateway quarantine. No relay call is needed for local rollback.
        TransferJournalState::Staged | TransferJournalState::TasksImported => {
            rollback(data_dir, gateway, journal)?;
            return Ok(RecoveryOutcome::RolledBack);
        }
        TransferJournalState::GatewayQuarantined | TransferJournalState::Activating => {}
    }

    // The relay is authoritative before touching either local database.
    let binding = match relay.binding(&journal.webhook_id) {
        Ok(binding) => binding,
        Err(_) => return Ok(RecoveryOutcome::Deferred),
    };
    let active_here = binding.hub_epoch == journal.old_hub_epoch + 1
        && binding.active_hub_node_id.as_deref() == Some(journal.target_hub_node_id.as_str());
    if active_here {
        finish_activation(
            data_dir, gateway, journal, relay, signer, keys, now_ms, false,
        )?;
        return Ok(RecoveryOutcome::Activated);
    }
    // Only the old epoch proves this transfer never activated remotely. A newer epoch, or the next epoch on another
    // node, is ambiguous for this journal: keep the quarantine (fenced, invisible, accepting nothing) and report it.
    if binding.hub_epoch == journal.old_hub_epoch {
        rollback(data_dir, gateway, journal)?;
        return Ok(RecoveryOutcome::RolledBack);
    }
    Err(TransferError::RelayState)
}

fn rollback(
    data_dir: &Path,
    gateway: &GatewayStore,
    mut journal: TransferJournal,
) -> Result<(), TransferError> {
    // Under this transfer's own target fence only; a webhook live here outside the transfer is refused.
    gateway
        .discard_activated_webhook_import(&journal.transfer_id, &journal.webhook_id)
        .map_err(|_| TransferError::Gateway)?;
    rollback_imported_webhook_task(data_dir, &journal.webhook_id, journal.task_created_at_ms)
        .map_err(|_| TransferError::ScheduledTasks)?;
    journal.state = TransferJournalState::RolledBack;
    journal.save(data_dir)?;
    Ok(())
}
