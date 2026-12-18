//! `ClientFrame` variants, part 13 of 13: `goat-team-routine/v2` (B-17, host status
//! [crate::TEAM_ROUTINES_V2_CAPABILITY]): saving a routine from the visual editor, its runs, a
//! person's answer to an approval step, and the 7-day trash. Calls `client_frame_enum!` in
//! `subscribe.rs`.

macro_rules! client_frame_team_routines {
    ($($variants:tt)*) => {
        client_frame_enum! {
            $($variants)*
            /// Save a routine from the visual editor: written as v1 (`<dataDir>/team-routines/<id>.json`)
            /// when it has no approval step, else as v2 (`<dataDir>/team-routines-v2/<id>.v2.json`).
            /// Answered by `teamRoutineSaved`. `replace` overwrites a routine with the same id.
            #[serde(deserialize_with = "closed_save_team_routine")]
            #[schemars(extend("additionalProperties" = false))]
            SaveTeamRoutine {
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                req_id: String,
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                client_request_id: String,
                definition: crate::TeamRoutineDefinitionInput,
                #[serde(default, skip_serializing_if = "std::ops::Not::not")]
                #[ts(as = "Option<bool>", optional)]
                replace: bool,
            },
            /// List the runs of v2 routines, newest first (at most 50), redacted for any client.
            /// Answered by `teamRoutineRuns`.
            #[serde(deserialize_with = "closed_list_team_routine_runs")]
            #[schemars(extend("additionalProperties" = false))]
            ListTeamRoutineRuns {
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                req_id: String,
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                client_request_id: String,
                #[serde(default, skip_serializing_if = "Option::is_none")]
                #[ts(optional)]
                #[schemars(length(min = 1, max = 64))]
                routine_id: Option<String>,
            },
            /// A person's answer to a waiting approval step (`wfapr_<runId>_<stepId>`). Local desktop
            /// only. A repeat with the same `clientRequestId` and arguments answers the first result;
            /// a different answer under that id is `idempotency_conflict`; a stale
            /// `expectedRevision` or an expired approval is a conflict. Answered by `teamRoutineRun`.
            #[serde(deserialize_with = "closed_decide_team_routine_approval")]
            #[schemars(extend("additionalProperties" = false))]
            DecideTeamRoutineApproval {
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                req_id: String,
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                client_request_id: String,
                #[schemars(length(min = 1, max = 128))]
                run_id: String,
                #[schemars(length(min = 1, max = 64))]
                step_id: String,
                #[schemars(length(min = 1, max = 256))]
                approval_request_id: String,
                decision: crate::TeamRoutineApprovalDecision,
                #[ts(type = "number")]
                expected_revision: u64,
            },
            /// Move a routine definition to the trash for 7 days (its waiting runs are cancelled and
            /// their approvals fail closed). Refused while a schedule still runs it unless `force`.
            /// Answered by `teamRoutineDeleted`.
            #[serde(deserialize_with = "closed_delete_team_routine")]
            #[schemars(extend("additionalProperties" = false))]
            DeleteTeamRoutine {
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                req_id: String,
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                client_request_id: String,
                #[schemars(length(min = 1, max = 64))]
                routine_id: String,
                #[serde(default, skip_serializing_if = "std::ops::Not::not")]
                #[ts(as = "Option<bool>", optional)]
                force: bool,
            },
            /// Restore a deleted routine from its receipt. A conflict when a routine with that id was
            /// created again meanwhile. Answered by `teamRoutineRestored`.
            #[serde(deserialize_with = "closed_restore_team_routine")]
            #[schemars(extend("additionalProperties" = false))]
            RestoreTeamRoutine {
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                req_id: String,
                #[serde(deserialize_with = "client_frame_id")]
                #[schemars(length(min = 1, max = 256))]
                client_request_id: String,
                #[schemars(length(min = 1, max = 128))]
                receipt_id: String,
            },
        }
    };
}
