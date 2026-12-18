use super::super::{manifest::canonical_sha256, transport::fake::FakeTransport};
use super::*;
use goat2_contracts::*;
use std::sync::atomic::Ordering;
use std::{
    collections::{BTreeMap, HashSet},
    sync::Mutex as StdMutex,
};

#[derive(Default)]
struct Holds(StdMutex<(HashSet<String>, HashSet<String>)>);
impl HoldStore for Holds {
    fn increment(&self, _: &ArtifactId, _: &ArtifactVersionId, h: &str) -> Result<(), String> {
        let mut state = self.0.lock().unwrap();
        if state.1.contains(h) {
            return Err("released".into());
        }
        state.0.insert(h.into());
        Ok(())
    }
    fn release(
        &self,
        _: &ArtifactId,
        _: &ArtifactVersionId,
        _: &str,
        h: &str,
    ) -> Result<(), String> {
        let mut state = self.0.lock().unwrap();
        state.0.remove(h);
        state.1.insert(h.into());
        Ok(())
    }
}
fn fixture() -> (ExternalPublishedManifest, ArtifactPublishReviewChallenge) {
    let artifact_id = ArtifactId::new(format!("art_{}", "1".repeat(32)));
    let manifest = ExternalPublishedManifest {
        snapshot_id: PublishedSnapshotId::new(format!("pub_{}", "3".repeat(32))),
        artifact_id: artifact_id.clone(),
        version: 1,
        kind: ArtifactKind::Html,
        title: "safe".into(),
        metadata: BTreeMap::new(),
        published_sha256: sha256_hex(b"body"),
        bytes: 4,
        visibility: ArtifactPublishVisibility::AnyoneWithLink,
        created_at_ms: 1,
        expires_at_ms: 100_000,
    };
    let challenge = ArtifactPublishReviewChallenge {
        approval_id: String::new(),
        owner_session_id: "session".into(),
        account_id: "account".into(),
        artifact_id,
        version_id: ArtifactVersionId::new(format!("artv_{}", "2".repeat(32))),
        source_sha256: sha256_hex(b"body"),
        published_sha256: manifest.published_sha256.clone(),
        external_manifest_sha256: canonical_sha256(&serde_json::to_value(&manifest).unwrap())
            .unwrap(),
        visibility: manifest.visibility,
        expires_at_ms: manifest.expires_at_ms,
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
    };
    (manifest, challenge)
}
#[tokio::test]
async fn review_binds_redacted_body_title_and_metadata_to_the_challenge() {
    let dir = tempfile::tempdir().unwrap();
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        Arc::new(Holds::default()),
        Arc::new(FakeTransport::default()),
        true,
        "https://example.invalid".into(),
    );
    service.recover().await.unwrap();
    let (manifest, challenge) = fixture();
    let secret = "ghp_0123456789abcdefghijklmnopqrstuvwxyzAB";
    let artifact = ArtifactRecord {
        artifact_id: manifest.artifact_id.clone(),
        title: secret.into(),
        kind: ArtifactKind::Html,
        status: ArtifactStatus::Active,
        project_id: None,
        thread_id: None,
        latest_version: 1,
        latest_version_id: challenge.version_id.clone(),
        capabilities: ArtifactCapabilities::default(),
        origin: ArtifactOrigin::Local,
        starred: false,
        version_count: None,
        pinned_count: 0,
        created_at_ms: 1,
        updated_at_ms: 1,
    };
    let version = ArtifactVersionRecord {
        artifact_id: artifact.artifact_id.clone(),
        version: 1,
        version_id: challenge.version_id,
        content_sha256: sha256_hex(secret.as_bytes()),
        raw_bytes: secret.len() as u64,
        stored_bytes: secret.len() as u64,
        pinned: false,
        change: ArtifactChange::Create,
        created_at_ms: 1,
    };
    let (review, output, body) = service
        .review(
            "session",
            "account",
            &artifact,
            &version,
            secret,
            &BTreeMap::from([("key".into(), secret.into())]),
            ArtifactPublishVisibility::AnyoneWithLink,
            100_000,
            1,
        )
        .unwrap();
    assert!(!body.contains(secret));
    assert!(!output.title.contains(secret));
    assert!(!output.metadata["key"].contains(secret));
    assert_eq!(
        review.external_manifest_sha256,
        canonical_sha256(&serde_json::to_value(&output).unwrap()).unwrap()
    );
    assert_eq!(review.findings.len(), 3);
    assert!(review.secret_findings_present);
    let paths = r"C:\Users\person\file /home/person";
    let mut path_version = version.clone();
    path_version.content_sha256 = sha256_hex(paths.as_bytes());
    let (path_review, _, _) = service
        .review(
            "session",
            "account",
            &artifact,
            &path_version,
            paths,
            &BTreeMap::new(),
            ArtifactPublishVisibility::AnyoneWithLink,
            100_000,
            1,
        )
        .unwrap();
    assert!(
        path_review
            .local_path_preview
            .iter()
            .any(|p| p == r"~\file")
    );
    assert!(path_review.local_path_preview.iter().any(|p| p == "~"));
    let published = service
        .publish(
            "reviewed",
            "session",
            &review.approval_id,
            &review.challenge_sha256,
            None,
            true,
            false,
            1,
        )
        .await
        .unwrap();
    assert_eq!(published.snapshot_id, output.snapshot_id);
    assert!(
        service
            .review(
                "session",
                "account",
                &artifact,
                &version,
                "changed",
                &BTreeMap::new(),
                ArtifactPublishVisibility::AnyoneWithLink,
                100_000,
                1
            )
            .is_err()
    );
}
#[tokio::test]
async fn recover_fences_delayed_upload_and_releases_once() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let holds = Arc::new(Holds::default());
    let transport = Arc::new(FakeTransport::default());
    let service = Arc::new(PublishService::new(
        index,
        holds.clone(),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    ));
    service.recover().await.unwrap();
    let (manifest, challenge) = fixture();
    let challenge = service
        .challenges
        .issue(challenge, &ArtifactCapabilities::default(), 0)
        .unwrap();
    service
        .challenges
        .attach_payload(&challenge.approval_id, manifest.clone(), "body".into())
        .unwrap();
    transport.pause_put.store(true, Ordering::Release);
    let task = {
        let s = service.clone();
        tokio::spawn(async move {
            s.publish(
                "one",
                "session",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                None,
                false,
                false,
                1,
            )
            .await
        })
    };
    transport.put_started.notified().await;
    assert_eq!(holds.0.lock().unwrap().0.len(), 1);
    service.recover().await.unwrap();
    service.recover().await.unwrap();
    transport.resume_put.notify_one();
    assert_eq!(task.await.unwrap().unwrap_err(), "publish_revoked");
    assert!(holds.0.lock().unwrap().0.is_empty());
    assert!(transport.objects.lock().await.is_empty());
    assert_eq!(service.list("account").unwrap().quota.apps, 0);
}
#[tokio::test]
async fn recovery_replays_every_persisted_boundary() {
    for stage in 0..5 {
        let dir = tempfile::tempdir().unwrap();
        let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
        let holds = Arc::new(Holds::default());
        let transport = Arc::new(FakeTransport::default());
        let (manifest, challenge) = fixture();
        let mut summary = PublishedAppSummary {
            snapshot_id: manifest.snapshot_id.clone(),
            artifact_id: manifest.artifact_id.clone(),
            version_id: challenge.version_id,
            version: 1,
            title: manifest.title.clone(),
            visibility: manifest.visibility,
            state: PublishedSnapshotState::Pending,
            url: None,
            created_at_ms: 1,
            expires_at_ms: 100_000,
            published_bytes: 4,
        };
        index
            .reserve("account", "approval", "session", &summary)
            .unwrap();
        let hold = PublishService::keys(&summary).0;
        if stage >= 1 {
            holds
                .increment(&summary.artifact_id, &summary.version_id, &hold)
                .unwrap();
        }
        if stage >= 2 {
            transport
                .put(UploadRequest {
                    manifest,
                    body: b"body".to_vec(),
                    passcode: None,
                })
                .await
                .unwrap();
        }
        if stage >= 3 {
            summary.state = PublishedSnapshotState::Active;
            index
                .transition(&summary, PublishedSnapshotState::Pending)
                .unwrap();
            summary.state = PublishedSnapshotState::Revoking;
            index
                .transition(&summary, PublishedSnapshotState::Active)
                .unwrap();
        }
        if stage == 4 {
            transport
                .delete(summary.snapshot_id.as_str())
                .await
                .unwrap();
            summary.state = PublishedSnapshotState::Revoked;
            index
                .transition(&summary, PublishedSnapshotState::Revoking)
                .unwrap();
        }
        let service = PublishService::new(
            index,
            holds.clone(),
            transport.clone(),
            true,
            "https://example.invalid".into(),
        );
        service.recover().await.unwrap();
        service.recover().await.unwrap();
        assert!(holds.0.lock().unwrap().0.is_empty(), "stage {stage}");
        assert!(transport.objects.lock().await.is_empty(), "stage {stage}");
        assert_eq!(
            service.list("account").unwrap().quota.apps,
            0,
            "stage {stage}"
        );
        assert!(
            holds
                .increment(&summary.artifact_id, &summary.version_id, &hold)
                .is_err()
        );
    }
}
#[tokio::test]
async fn concurrent_identical_publishes_share_one_request() {
    let dir = tempfile::tempdir().unwrap();
    let holds = Arc::new(Holds::default());
    let transport = Arc::new(FakeTransport::default());
    let service = Arc::new(PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        holds,
        transport.clone(),
        true,
        "https://example.invalid".into(),
    ));
    service.recover().await.unwrap();
    let (manifest, challenge) = fixture();
    let challenge = service
        .challenges
        .issue(challenge, &ArtifactCapabilities::default(), 0)
        .unwrap();
    service
        .challenges
        .attach_payload(&challenge.approval_id, manifest.clone(), "body".into())
        .unwrap();
    transport.pause_put.store(true, Ordering::Release);
    let launch = |session: &'static str| {
        let s = service.clone();
        let c = challenge.clone();
        tokio::spawn(async move {
            s.publish(
                "same",
                session,
                &c.approval_id,
                &c.challenge_sha256,
                None,
                false,
                false,
                1,
            )
            .await
        })
    };
    let first = launch("session");
    transport.put_started.notified().await;
    let second = launch("reconnected");
    transport.resume_put.notify_one();
    assert_eq!(
        first.await.unwrap().unwrap(),
        second.await.unwrap().unwrap()
    );
    assert_eq!(service.list("account").unwrap().quota.apps, 1);
    assert_eq!(transport.objects.lock().await.len(), 1);
}
#[tokio::test]
async fn private_publication_has_no_public_url() {
    let dir = tempfile::tempdir().unwrap();
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        Arc::new(Holds::default()),
        Arc::new(FakeTransport::default()),
        true,
        "https://example.invalid".into(),
    );
    service.recover().await.unwrap();
    let (mut manifest, mut challenge) = fixture();
    manifest.visibility = ArtifactPublishVisibility::PrivateOwnerOnly;
    challenge.visibility = manifest.visibility;
    challenge.external_manifest_sha256 =
        canonical_sha256(&serde_json::to_value(&manifest).unwrap()).unwrap();
    let challenge = service
        .challenges
        .issue(challenge, &ArtifactCapabilities::default(), 0)
        .unwrap();
    service
        .challenges
        .attach_payload(&challenge.approval_id, manifest, "body".into())
        .unwrap();
    let summary = service
        .publish(
            "private",
            "session",
            &challenge.approval_id,
            &challenge.challenge_sha256,
            None,
            false,
            false,
            1,
        )
        .await
        .unwrap();
    assert!(summary.url.is_none());
    assert!(service.list("account").unwrap().apps[0].url.is_none());
}
#[tokio::test]
async fn replay_and_expiry_release_quota() {
    let dir = tempfile::tempdir().unwrap();
    let holds = Arc::new(Holds::default());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        holds.clone(),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    );
    service.recover().await.unwrap();
    let (manifest, challenge) = fixture();
    let challenge = service
        .challenges
        .issue(challenge, &ArtifactCapabilities::default(), 0)
        .unwrap();
    service
        .challenges
        .attach_payload(&challenge.approval_id, manifest.clone(), "body".into())
        .unwrap();
    let publish = |redacted: bool| {
        service.publish(
            "one",
            "session",
            &challenge.approval_id,
            &challenge.challenge_sha256,
            None,
            redacted,
            false,
            1,
        )
    };
    let first = publish(false).await.unwrap();
    assert_eq!(first, publish(false).await.unwrap());
    assert_eq!(
        first,
        service
            .publish(
                "one",
                "reconnected",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                None,
                false,
                false,
                1,
            )
            .await
            .unwrap()
    );
    assert_eq!(publish(true).await.unwrap_err(), "idempotency_key_reused");
    assert_eq!(service.list("account").unwrap().quota.apps, 1);
    let snapshot = first.snapshot_id.as_str();
    let changed = service
        .visibility_request(
            "visibility",
            "account",
            snapshot,
            ArtifactPublishVisibility::PrivateOwnerOnly,
            None,
        )
        .await
        .unwrap();
    assert_eq!(
        changed,
        service
            .visibility_request(
                "visibility",
                "account",
                snapshot,
                ArtifactPublishVisibility::PrivateOwnerOnly,
                None
            )
            .await
            .unwrap()
    );
    assert_eq!(
        service
            .visibility_request(
                "visibility",
                "account",
                snapshot,
                ArtifactPublishVisibility::AnyoneWithLink,
                None
            )
            .await
            .unwrap_err(),
        "idempotency_key_reused"
    );
    *transport.fail.lock().await = Some("delete".into());
    assert!(service.sweep_expired(100_000).await.is_err());
    assert_eq!(service.list("account").unwrap().quota.apps, 1);
    *transport.fail.lock().await = None;
    service.sweep_expired(100_000).await.unwrap();
    let revoked = service
        .unpublish_request("revoke", "account", snapshot)
        .await
        .unwrap();
    assert_eq!(
        revoked,
        service
            .unpublish_request("revoke", "account", snapshot)
            .await
            .unwrap()
    );
    assert_eq!(service.list("account").unwrap().quota.apps, 0);
    assert!(holds.0.lock().unwrap().0.is_empty());
}

#[test]
fn passcode_is_required_only_for_passcode_visibility() {
    assert!(check_passcode(ArtifactPublishVisibility::PasscodeProtected, None).is_err());
    assert!(check_passcode(ArtifactPublishVisibility::PasscodeProtected, Some("short")).is_err());
    assert!(
        check_passcode(
            ArtifactPublishVisibility::PasscodeProtected,
            Some(&"x".repeat(129))
        )
        .is_err()
    );
    assert!(
        check_passcode(
            ArtifactPublishVisibility::PasscodeProtected,
            Some("12345678")
        )
        .is_ok()
    );
    assert!(check_passcode(ArtifactPublishVisibility::AnyoneWithLink, Some("12345678")).is_err());
}

#[tokio::test]
async fn first_execution_requires_the_original_live_session() {
    let dir = tempfile::tempdir().unwrap();
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    );
    service.recover().await.unwrap();
    let (manifest, challenge) = fixture();
    let challenge = service
        .challenges
        .issue(challenge, &ArtifactCapabilities::default(), 0)
        .unwrap();
    service
        .challenges
        .attach_payload(&challenge.approval_id, manifest, "body".into())
        .unwrap();
    assert_eq!(
        service
            .publish(
                "wrong",
                "other",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                None,
                false,
                false,
                1
            )
            .await
            .unwrap_err(),
        "challenge_mismatch"
    );
    service.challenges.drop_session("session");
    assert_eq!(
        service
            .publish(
                "closed",
                "session",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                None,
                false,
                false,
                1
            )
            .await
            .unwrap_err(),
        "challenge_expired"
    );
    assert!(transport.objects.lock().await.is_empty());
}
