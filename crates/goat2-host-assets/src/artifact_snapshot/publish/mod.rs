pub mod challenge;
pub mod index;
pub mod manifest;
pub mod quota;
pub mod registry;
pub mod service;
pub mod transport;

#[cfg(test)]
mod tests {
    use super::super::{
        keys::PublishRootKey,
        published::{OwnerReview, PublishRequest, PublishedSnapshotStore, scan},
        sha256_hex,
    };
    use goat2_contracts::{
        ArtifactCapabilities, ArtifactChange, ArtifactId, ArtifactKind, ArtifactOrigin,
        ArtifactRecord, ArtifactStatus, ArtifactVersionId, ArtifactVersionRecord,
    };
    use std::sync::Arc;

    #[test]
    fn published_record_redacts_title() {
        let dir = tempfile::tempdir().unwrap();
        let store = PublishedSnapshotStore::open(
            dir.path(),
            PublishRootKey::from_bytes([7; 32]).signing_key(),
            Arc::new(|| 1000),
        )
        .unwrap();
        let artifact_id = ArtifactId::new(format!("art_{}", "1".repeat(32)));
        let version_id = ArtifactVersionId::new(format!("artv_{}", "2".repeat(32)));
        let artifact = ArtifactRecord {
            artifact_id: artifact_id.clone(),
            title: "notes /Users/person/private".into(),
            kind: ArtifactKind::Markdown,
            status: ArtifactStatus::Active,
            project_id: None,
            thread_id: None,
            latest_version: 1,
            latest_version_id: version_id.clone(),
            capabilities: ArtifactCapabilities::default(),
            origin: ArtifactOrigin::Local,
            starred: false,
            version_count: None,
            pinned_count: 0,
            created_at_ms: 1,
            updated_at_ms: 1,
        };
        let version = ArtifactVersionRecord {
            artifact_id,
            version: 1,
            version_id,
            content_sha256: sha256_hex(b"body"),
            raw_bytes: 4,
            stored_bytes: 4,
            pinned: false,
            change: ArtifactChange::Create,
            created_at_ms: 1,
        };
        let review = OwnerReview {
            review_sha256: scan("body").review_sha256,
        };
        let record = store
            .create(PublishRequest {
                artifact: &artifact,
                version: &version,
                text: "body",
                review: Some(&review),
                ttl_ms: 1000,
            })
            .unwrap();
        assert_eq!(record.title, "notes ~/private");
        assert_eq!(
            store.serve(&record.snapshot_id).unwrap().0.title,
            "notes ~/private"
        );
    }
}

#[cfg(test)]
mod manifest_tests {
    use super::manifest::{canonical_sha256, scan_fields};
    use std::collections::BTreeMap;

    #[test]
    fn scans_every_field_and_hashes_canonical_keys() {
        let mut metadata = BTreeMap::new();
        metadata.insert("owner".to_owned(), "/Users/person/private".to_owned());
        metadata.insert("note".to_owned(), "safe".to_owned());
        let scanned = scan_fields(
            "body /Users/person/file",
            "title /Users/person/file",
            &metadata,
        );
        assert_eq!(scanned.body, "body ~/file");
        assert_eq!(scanned.title, "title ~/file");
        assert_eq!(scanned.metadata["owner"], "~/private");
        assert_eq!(scanned.findings.len(), 3);
        let a: serde_json::Value = serde_json::from_str(r#"{"z":1,"a":{"x":2,"b":3}}"#).unwrap();
        let b: serde_json::Value = serde_json::from_str(r#"{"a":{"b":3,"x":2},"z":1}"#).unwrap();
        assert_eq!(canonical_sha256(&a).unwrap(), canonical_sha256(&b).unwrap());
    }
}

#[cfg(test)]
mod challenge_tests {
    use super::{challenge::ChallengeBook, manifest::scan_fields};
    use goat2_contracts::*;
    use std::collections::BTreeMap;

    fn challenge() -> ArtifactPublishReviewChallenge {
        ArtifactPublishReviewChallenge {
            approval_id: String::new(),
            owner_session_id: "session".into(),
            account_id: "account".into(),
            artifact_id: ArtifactId::new(format!("art_{}", "1".repeat(32))),
            version_id: ArtifactVersionId::new(format!("artv_{}", "2".repeat(32))),
            source_sha256: "source".into(),
            published_sha256: "body".into(),
            external_manifest_sha256: "manifest".into(),
            visibility: ArtifactPublishVisibility::AnyoneWithLink,
            expires_at_ms: 100_000,
            upload_destination: "https://example.invalid".into(),
            challenge_sha256: String::new(),
            findings: vec![],
            secret_findings_present: false,
            local_path_preview: vec![],
            published_bytes: 4,
            quota: PublishQuotaView {
                apps: 0,
                apps_max: 50,
                bytes: 0,
                bytes_max: PUBLISH_MAX_ACCOUNT_BYTES,
                snapshot_max: PUBLISH_MAX_SNAPSHOT_BYTES,
            },
        }
    }
    #[test]
    fn review_challenges_are_bounded_and_expired_entries_are_reclaimed() {
        let book = ChallengeBook::default();
        let mut input = challenge();
        input.expires_at_ms = PUBLISH_CHALLENGE_TTL_MS * 3;
        for _ in 0..32 {
            book.issue(input.clone(), &ArtifactCapabilities::default(), 0)
                .unwrap();
        }
        assert!(
            book.issue(input.clone(), &ArtifactCapabilities::default(), 0)
                .is_err()
        );
        assert!(
            book.issue(
                input,
                &ArtifactCapabilities::default(),
                PUBLISH_CHALLENGE_TTL_MS
            )
            .is_ok()
        );
    }
    #[test]
    fn title_and_metadata_secrets_are_scanned() {
        let secret = "ghp_0123456789abcdefghijklmnopqrstuvwxyzAB";
        let scanned = scan_fields(
            "safe",
            secret,
            &BTreeMap::from([("note".into(), secret.into())]),
        );
        assert!(!scanned.title.contains(secret));
        assert!(!scanned.metadata["note"].contains(secret));
        assert!(
            scanned
                .findings
                .iter()
                .any(|f| f.field == PublishFindingField::Title
                    && f.kind == PublishFindingKind::Secret)
        );
        assert!(
            scanned
                .findings
                .iter()
                .any(|f| f.field == PublishFindingField::Metadata
                    && f.kind == PublishFindingKind::Secret)
        );
    }
    #[test]
    fn approvals_are_bound_single_use_and_require_findings_consent() {
        let book = ChallengeBook::default();
        let mut input = challenge();
        input.findings = vec![
            PublishFinding {
                line: 1,
                kind: PublishFindingKind::Secret,
                field: PublishFindingField::Title,
            },
            PublishFinding {
                line: 1,
                kind: PublishFindingKind::LocalPath,
                field: PublishFindingField::Metadata,
            },
        ];
        let c = book
            .issue(input, &ArtifactCapabilities::default(), 0)
            .unwrap();
        assert_eq!(
            book.redeem(&c.approval_id, "other", &c.challenge_sha256, 1, true, true)
                .unwrap_err(),
            "challenge_mismatch"
        );
        assert_eq!(
            book.redeem(
                &c.approval_id,
                "session",
                &c.challenge_sha256,
                1,
                false,
                false
            )
            .unwrap_err(),
            "secret_findings_present"
        );
        assert_eq!(
            book.redeem(
                &c.approval_id,
                "session",
                &c.challenge_sha256,
                1,
                true,
                false
            )
            .unwrap_err(),
            "local_path_approval_required"
        );
        assert!(
            book.redeem(
                &c.approval_id,
                "session",
                &c.challenge_sha256,
                1,
                true,
                true
            )
            .is_ok()
        );
        assert!(
            book.redeem(
                &c.approval_id,
                "session",
                &c.challenge_sha256,
                1,
                true,
                true
            )
            .is_err()
        );
        let c = book
            .issue(challenge(), &ArtifactCapabilities::default(), 0)
            .unwrap();
        book.drop_session("session");
        assert!(
            book.redeem(
                &c.approval_id,
                "session",
                &c.challenge_sha256,
                1,
                true,
                true
            )
            .is_err()
        );
        let c = book
            .issue(challenge(), &ArtifactCapabilities::default(), 0)
            .unwrap();
        assert!(
            book.redeem(
                &c.approval_id,
                "session",
                &c.challenge_sha256,
                PUBLISH_CHALLENGE_TTL_MS,
                true,
                true
            )
            .is_err()
        );
    }
    #[test]
    fn invalid_limits_and_capabilities_are_refused() {
        let book = ChallengeBook::default();
        let mut caps = ArtifactCapabilities {
            ai: true,
            ..ArtifactCapabilities::default()
        };
        assert!(book.issue(challenge(), &caps, 0).is_err());
        caps.ai = false;
        caps.offline_snapshot = true;
        assert!(book.issue(challenge(), &caps, 0).is_err());
        let mut c = challenge();
        c.published_bytes = PUBLISH_MAX_SNAPSHOT_BYTES + 1;
        assert!(book.issue(c, &ArtifactCapabilities::default(), 0).is_err());
        let mut c = challenge();
        c.expires_at_ms = 90 * 24 * 60 * 60 * 1000 + 1;
        assert!(book.issue(c, &ArtifactCapabilities::default(), 0).is_err());
    }
}
