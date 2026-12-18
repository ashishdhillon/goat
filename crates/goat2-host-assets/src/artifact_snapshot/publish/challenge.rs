//! Short-lived approvals bound to the exact publication and its owner session.
use super::super::random_hex_128;
use super::manifest::{ExternalPublishedManifest, canonical_sha256};
use goat2_contracts::{
    ArtifactCapabilities, ArtifactPublishReviewChallenge, PUBLISH_CHALLENGE_TTL_MS,
    PUBLISH_MAX_SNAPSHOT_BYTES, PublishFindingKind,
};
use std::{collections::HashMap, sync::Mutex};

const MAX_TTL_MS: u64 = 90 * 24 * 60 * 60 * 1000;
const MAX_SESSION_CHALLENGES: usize = 32;
const MAX_CHALLENGES: usize = 1024;

type ReviewPayload = (ExternalPublishedManifest, String);
type Entry = (ArtifactPublishReviewChallenge, u64, Option<ReviewPayload>);

#[derive(Default)]
pub struct ChallengeBook {
    entries: Mutex<HashMap<String, Entry>>,
}

impl ChallengeBook {
    /// Issue a challenge after scanning all externally published fields.
    pub fn issue(
        &self,
        mut challenge: ArtifactPublishReviewChallenge,
        capabilities: &ArtifactCapabilities,
        now: u64,
    ) -> Result<ArtifactPublishReviewChallenge, &'static str> {
        if capabilities.ai || capabilities.offline_snapshot {
            return Err("unsupported_capabilities");
        }
        if challenge.expires_at_ms <= now || challenge.expires_at_ms - now > MAX_TTL_MS {
            return Err("invalid_expiry");
        }
        if challenge.published_bytes > PUBLISH_MAX_SNAPSHOT_BYTES {
            return Err("snapshot_too_large");
        }
        challenge.approval_id = random_hex_128().map_err(|_| "randomness_unavailable")?;
        challenge.challenge_sha256 = canonical_sha256(&serde_json::json!({
            "ownerSessionId": challenge.owner_session_id, "accountId": challenge.account_id,
            "artifactId": challenge.artifact_id, "versionId": challenge.version_id,
            "sourceSha256": challenge.source_sha256, "publishedSha256": challenge.published_sha256,
            "externalManifestSha256": challenge.external_manifest_sha256, "visibility": challenge.visibility,
            "expiresAtMs": challenge.expires_at_ms, "uploadDestination": challenge.upload_destination,
            "approvalId": challenge.approval_id,
        })).map_err(|_| "invalid_challenge")?;
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        entries.retain(|_, (_, expires, _)| *expires > now);
        if entries.len() >= MAX_CHALLENGES
            || entries
                .values()
                .filter(|(c, _, _)| c.owner_session_id == challenge.owner_session_id)
                .count()
                >= MAX_SESSION_CHALLENGES
        {
            return Err("too_many_challenges");
        }
        entries.insert(
            challenge.approval_id.clone(),
            (
                challenge.clone(),
                now.saturating_add(PUBLISH_CHALLENGE_TTL_MS)
                    .min(challenge.expires_at_ms),
                None,
            ),
        );
        Ok(challenge)
    }

    pub(crate) fn attach_payload(
        &self,
        approval_id: &str,
        manifest: ExternalPublishedManifest,
        body: String,
    ) -> Result<(), &'static str> {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        let entry = entries.get_mut(approval_id).ok_or("invalid_approval")?;
        entry.2 = Some((manifest, body));
        Ok(())
    }

    pub(crate) fn payload(
        &self,
        approval_id: &str,
    ) -> Result<(ExternalPublishedManifest, String), &'static str> {
        self.entries
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(approval_id)
            .and_then(|entry| entry.2.clone())
            .ok_or("challenge_expired")
    }

    /// Redeem once, only for the session that reviewed it.
    pub fn redeem(
        &self,
        approval_id: &str,
        owner_session_id: &str,
        hash: &str,
        now: u64,
        publish_redacted_copy: bool,
        approve_local_paths: bool,
    ) -> Result<ArtifactPublishReviewChallenge, &'static str> {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        entries.retain(|_, (_, expires, _)| *expires > now);
        let (challenge, expires, _) = entries.get(approval_id).ok_or("challenge_expired")?;
        if now >= *expires {
            return Err("challenge_expired");
        }
        if challenge.owner_session_id != owner_session_id || challenge.challenge_sha256 != hash {
            return Err("challenge_mismatch");
        }
        if challenge
            .findings
            .iter()
            .any(|f| f.kind == PublishFindingKind::Secret)
            && !publish_redacted_copy
        {
            return Err("secret_findings_present");
        }
        if challenge
            .findings
            .iter()
            .any(|f| f.kind == PublishFindingKind::LocalPath)
            && !approve_local_paths
        {
            return Err("local_path_approval_required");
        }
        let result = challenge.clone();
        entries.remove(approval_id);
        Ok(result)
    }

    pub fn drop_session(&self, owner_session_id: &str) {
        self.entries
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .retain(|_, (c, _, _)| c.owner_session_id != owner_session_id);
    }
}
