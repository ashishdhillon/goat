//! The scheduler port's answers to the `goat-team-routine/v2` frames (B-17).

use std::sync::Arc;

use goat2_contracts::{CommandValue, is_workflow_approval_id};
use goat2_host_ports::scheduled_tasks::{ScheduleError, ScheduledTaskService};

use super::engine::DecideRequest;
use crate::api::Command;
use crate::core::Host;
use crate::runner::Runner;

/// Serves one frame. Every answer about runs is the redacted view.
pub async fn serve(
    service: &Arc<ScheduledTaskService>,
    host: &Host,
    command: Command,
) -> Result<CommandValue, ScheduleError> {
    let data_dir = host.options().data_dir.clone();
    match command {
        Command::ListTeamRoutines { .. } => {
            let mut catalog =
                crate::team_routines::list_team_routines_for_ui(&data_dir.join("team-routines"))?;
            super::append_v2_catalog(&data_dir, &mut catalog);
            Ok(CommandValue {
                team_routines: Some(Box::new(catalog)),
                ..CommandValue::default()
            })
        }
        Command::SaveTeamRoutine {
            definition,
            replace,
            ..
        } => Ok(CommandValue {
            team_routine_saved: Some(Box::new(super::save_routine(
                &data_dir, definition, replace,
            )?)),
            ..CommandValue::default()
        }),
        Command::ListTeamRoutineRuns { routine_id, .. } => Ok(CommandValue {
            team_routine_runs: Some(Box::new(super::list_runs(
                &data_dir,
                routine_id.as_deref(),
            )?)),
            ..CommandValue::default()
        }),
        Command::DecideTeamRoutineApproval {
            client_request_id,
            run_id,
            step_id,
            approval_request_id,
            decision,
            expected_revision,
            ..
        } => {
            if !is_workflow_approval_id(&approval_request_id) {
                return Err(ScheduleError::InvalidRequest(
                    "approvalRequestId is not a workflow approval".into(),
                ));
            }
            let request = DecideRequest {
                client_request_id,
                run_id,
                step_id,
                approval_request_id,
                decision,
                expected_revision,
            };
            let runner = Runner(Arc::clone(service));
            Ok(CommandValue {
                team_routine_run: Some(Box::new(super::decide(&runner, host, request)?)),
                ..CommandValue::default()
            })
        }
        Command::DeleteTeamRoutine {
            routine_id, force, ..
        } => {
            let schedules = service.list_tasks(None)?;
            let uses: Vec<(String, Option<String>)> = schedules
                .into_iter()
                .map(|t| (t.prompt, t.team_routine_v2_ref))
                .collect();
            Ok(CommandValue {
                team_routine_deleted: Some(Box::new(super::delete_routine(
                    &data_dir,
                    &uses,
                    &routine_id,
                    force,
                )?)),
                ..CommandValue::default()
            })
        }
        Command::RestoreTeamRoutine { receipt_id, .. } => Ok(CommandValue {
            team_routine_restored: Some(Box::new(super::restore_routine(&data_dir, &receipt_id)?)),
            ..CommandValue::default()
        }),
        _ => Err(ScheduleError::InvalidRequest(
            "not a team routine frame".into(),
        )),
    }
}
