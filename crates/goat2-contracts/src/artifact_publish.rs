//! Wire contracts for publishing immutable artifact snapshots.
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use ts_rs::TS;

pub const PUBLISH_MAX_APPS: u32 = 50;
pub const PUBLISH_MAX_SNAPSHOT_BYTES: u64 = 2 * 1024 * 1024;
pub const PUBLISH_MAX_ACCOUNT_BYTES: u64 = 50 * 1024 * 1024;
pub const PUBLISH_CHALLENGE_TTL_MS: u64 = 600_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ArtifactPublishVisibility {
    PrivateOwnerOnly,
    AnyoneWithLink,
    PasscodeProtected,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PublishedSnapshotState {
    Pending,
    Active,
    Revoking,
    Revoked,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PublishFindingKind {
    Secret,
    LocalPath,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PublishFindingField {
    Body,
    Title,
    Metadata,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PublishFinding {
    pub line: u32,
    pub kind: PublishFindingKind,
    pub field: PublishFindingField,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PublishQuotaView {
    pub apps: u32,
    pub apps_max: u32,
    pub bytes: u64,
    pub bytes_max: u64,
    pub snapshot_max: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactPublishReviewChallenge {
    pub approval_id: String,
    pub owner_session_id: String,
    pub account_id: String,
    pub artifact_id: crate::ArtifactId,
    pub version_id: crate::ArtifactVersionId,
    pub source_sha256: String,
    pub published_sha256: String,
    pub external_manifest_sha256: String,
    pub visibility: ArtifactPublishVisibility,
    pub expires_at_ms: u64,
    pub upload_destination: String,
    pub challenge_sha256: String,
    pub findings: Vec<PublishFinding>,
    pub secret_findings_present: bool,
    pub local_path_preview: Vec<String>,
    pub published_bytes: u64,
    pub quota: PublishQuotaView,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PublishedAppSummary {
    pub snapshot_id: crate::PublishedSnapshotId,
    pub artifact_id: crate::ArtifactId,
    pub version_id: crate::ArtifactVersionId,
    pub version: u32,
    pub title: String,
    pub visibility: ArtifactPublishVisibility,
    pub state: PublishedSnapshotState,
    pub url: Option<String>,
    pub created_at_ms: u64,
    pub expires_at_ms: u64,
    pub published_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PublishedAppsResult {
    pub apps: Vec<PublishedAppSummary>,
    pub quota: PublishQuotaView,
    pub configured: bool,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct PublishedAppOpenResult {
    pub url: String,
    pub expires_at_ms: u64,
}
