//! GOAT 2 host: scheduled task background ticker, dispatch runner, watch settlement, and webhook
//! consumer, moved up out of `goat2-host-core` (P16-1 C1.4).
//!
//! `goat2-host-core` reaches this crate only through [goat2_host_core::scheduled_tasks::SchedulerPort],
//! which [SchedulerDispatch] implements and `goat2-host` installs on [HostOptions::with_scheduler_runner].

use std::sync::Arc;

use async_trait::async_trait;
use goat2_host_core::core::Host;
use goat2_host_core::scheduled_tasks::{
    RunNowOutcome, ScheduleError, ScheduledTaskService, SchedulerPort, guards::ScheduleWakes,
};

pub mod email_trigger;
pub mod gate_script;
pub mod quiet;
pub mod runner;
pub mod team_routines;
pub mod team_routines_v2;

// Path aliases so moved files keep resolving `crate::...` paths cleanly.
pub(crate) use goat2_host_core::{api, bot, core, gateway, util};
#[cfg(test)]
pub(crate) use goat2_host_core::{engine, stall, store, test_store};
#[cfg(test)]
pub(crate) use goat2_host_ports::scheduled_tasks::*;
#[cfg(not(test))]
pub(crate) use goat2_host_ports::scheduled_tasks::{
    LastRunRecord, RunSettlement, ScheduleClock, ScheduleStore, StoredSchedule, TaskRecord,
    WebhookDeliveryRecord, time,
};

/// Installs the scheduled-task background runner on [HostOptions::with_scheduler_runner].
pub struct SchedulerDispatch;

#[async_trait]
impl SchedulerPort for SchedulerDispatch {
    fn start_background(&self, service: &Arc<ScheduledTaskService>, host: &Host) {
        runner::Runner(Arc::clone(service)).start_background(host);
        // v2 runs that were not over when the host stopped resume from their records (B-17).
        let recover = tokio::spawn(team_routines_v2::executor::recover_all(
            runner::Runner(Arc::clone(service)),
            host.clone(),
        ));
        host.track(&recover);
    }

    fn start_webhook_consumer(
        &self,
        service: &Arc<ScheduledTaskService>,
        host: &Host,
        gateway: Arc<crate::gateway::store::GatewayStore>,
    ) {
        runner::Runner(Arc::clone(service)).start_webhook_consumer(host, gateway);
    }

    async fn run_now(
        &self,
        service: &Arc<ScheduledTaskService>,
        host: &Host,
        task_id: &str,
        caller_project_id: Option<&str>,
    ) -> Result<RunNowOutcome, ScheduleError> {
        runner::Runner(Arc::clone(service))
            .run_now(host, task_id, caller_project_id)
            .await
    }

    async fn purge_wakes(
        &self,
        service: &Arc<ScheduledTaskService>,
        host: &Host,
        task_id: &str,
        wakes: ScheduleWakes,
    ) {
        runner::Runner(Arc::clone(service))
            .purge_wakes(host, task_id, wakes)
            .await;
        // A deleted schedule's v2 runs that wait for a person are cancelled (fail closed).
        team_routines_v2::cancel_runs_of_schedule(&host.options().data_dir, task_id);
    }

    fn list_team_routines(
        &self,
        host: &Host,
    ) -> Result<goat2_contracts::TeamRoutinesListResult, ScheduleError> {
        let data_dir = &host.options().data_dir;
        let mut catalog =
            team_routines::list_team_routines_for_ui(&data_dir.join("team-routines"))?;
        team_routines_v2::append_v2_catalog(data_dir, &mut catalog);
        Ok(catalog)
    }

    async fn team_routine_command(
        &self,
        service: &Arc<ScheduledTaskService>,
        host: &Host,
        command: crate::api::Command,
    ) -> Result<goat2_contracts::CommandValue, ScheduleError> {
        team_routines_v2::frames::serve(service, host, command).await
    }
}

#[cfg(test)]
pub(crate) mod scheduled_tasks {
    #[allow(unused_imports)] // reason: re-exported for moved test modules
    pub use goat2_host_ports::scheduled_tasks::*;
}

#[cfg(test)]
mod cadence_tests;
#[cfg(test)]
mod gateway_webhook_tests;
#[cfg(test)]
mod part8_autonomy_tests;
#[cfg(test)]
mod tests;
