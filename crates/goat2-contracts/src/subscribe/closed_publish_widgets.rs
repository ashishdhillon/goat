//! Closed decoders for publish and home widget frames.

use super::*;

fn publish_passcode<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    let value =
        String::deserialize(d).map_err(|_| serde::de::Error::custom("invalid client frame"))?;
    if !(8..=128).contains(&value.chars().count()) {
        return Err(serde::de::Error::custom("invalid client frame"));
    }
    Ok(Some(value))
}
closed_frame!(closed_scan_artifact_for_publish, (String, String, crate::ArtifactId, u32, crate::ArtifactPublishVisibility, u64), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    artifact_id: crate::ArtifactId,
    version: u32,
    visibility: crate::ArtifactPublishVisibility,
    ttl_ms: u64
}, |r: Raw| (r.req_id, r.client_request_id, r.artifact_id, r.version, r.visibility, r.ttl_ms));
closed_frame!(closed_publish_artifact_snapshot, (String, String, String, String, bool, bool, Option<String>), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    approval_id: String,
    challenge_sha256: String,
    approve_local_paths: bool,
    publish_redacted_copy: bool,
    #[serde(default, deserialize_with = "publish_passcode")] passcode: Option<String>
}, |r: Raw| (r.req_id, r.client_request_id, r.approval_id, r.challenge_sha256, r.approve_local_paths, r.publish_redacted_copy, r.passcode));
closed_frame!(closed_unpublish_artifact_snapshot, (String, String, crate::PublishedSnapshotId), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    snapshot_id: crate::PublishedSnapshotId
}, |r: Raw| (r.req_id, r.client_request_id, r.snapshot_id));
closed_frame!(closed_list_published_apps, (String, String, Option<crate::ArtifactId>), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    #[serde(default, deserialize_with = "crate::serde_util::present_nonnull")] artifact_id: Option<crate::ArtifactId>
}, |r: Raw| (r.req_id, r.client_request_id, r.artifact_id));
closed_frame!(closed_update_published_app_visibility, (String, String, crate::PublishedSnapshotId, crate::ArtifactPublishVisibility, Option<String>), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    snapshot_id: crate::PublishedSnapshotId,
    visibility: crate::ArtifactPublishVisibility,
    #[serde(default, deserialize_with = "publish_passcode")] passcode: Option<String>
}, |r: Raw| (r.req_id, r.client_request_id, r.snapshot_id, r.visibility, r.passcode));
closed_frame!(closed_open_published_app, (String, String, crate::PublishedSnapshotId), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    snapshot_id: crate::PublishedSnapshotId
}, |r: Raw| (r.req_id, r.client_request_id, r.snapshot_id));
closed_frame!(closed_list_home_widgets, (String, String), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String
}, |r: Raw| (r.req_id, r.client_request_id));
closed_frame!(closed_upsert_home_widget_spec, (String, String, crate::HomeWidgetSpec), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    spec: crate::HomeWidgetSpec
}, |r: Raw| (r.req_id, r.client_request_id, r.spec));
closed_frame!(closed_delete_home_widget_spec, (String, String, String), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    spec_id: String
}, |r: Raw| (r.req_id, r.client_request_id, r.spec_id));
closed_frame!(closed_run_home_widget_now, (String, String, String), {
    #[serde(deserialize_with = "client_frame_id")] req_id: String,
    #[serde(deserialize_with = "client_frame_id")] client_request_id: String,
    spec_id: String
}, |r: Raw| (r.req_id, r.client_request_id, r.spec_id));
closed_frame!(closed_subscribe_home_widgets, String, {
    #[serde(deserialize_with = "client_frame_id")] sub_id: String
}, |r: Raw| r.sub_id);
