//! Closed decoders of the `goat-team-routine/v2` frames (B-17).

use super::*;

pub(super) type SaveTeamRoutineFields = (String, String, crate::TeamRoutineDefinitionInput, bool);
closed_frame!(closed_save_team_routine, SaveTeamRoutineFields, {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    definition: crate::TeamRoutineDefinitionInput,
    #[serde(default)] replace: bool
}, |r: Raw| (r.req_id, r.client_request_id, r.definition, r.replace));
closed_frame!(closed_list_team_routine_runs, (String, String, Option<String>), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    #[serde(default, deserialize_with = "crate::serde_util::present_nonnull")] routine_id: Option<String>
}, |r: Raw| (r.req_id, r.client_request_id, r.routine_id));
pub(super) type DecideTeamRoutineApprovalFields = (
    String,
    String,
    String,
    String,
    String,
    crate::TeamRoutineApprovalDecision,
    u64,
);
closed_frame!(closed_decide_team_routine_approval, DecideTeamRoutineApprovalFields, {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    run_id: String,
    step_id: String,
    approval_request_id: String,
    decision: crate::TeamRoutineApprovalDecision,
    expected_revision: u64
}, |r: Raw| (
    r.req_id,
    r.client_request_id,
    r.run_id,
    r.step_id,
    r.approval_request_id,
    r.decision,
    r.expected_revision,
));
closed_frame!(closed_delete_team_routine, (String, String, String, bool), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    routine_id: String,
    #[serde(default)] force: bool
}, |r: Raw| (r.req_id, r.client_request_id, r.routine_id, r.force));
closed_frame!(closed_restore_team_routine, (String, String, String), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    receipt_id: String
}, |r: Raw| (r.req_id, r.client_request_id, r.receipt_id));
