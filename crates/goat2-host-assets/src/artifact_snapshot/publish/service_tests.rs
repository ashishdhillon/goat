use super::super::{manifest::canonical_sha256, transport::fake::FakeTransport};
use super::*;
use goat2_contracts::*;
use std::sync::atomic::Ordering;
use std::{
    collections::{BTreeMap, HashSet},
    sync::Mutex as StdMutex,
};

#[derive(Default)]
struct Holds(StdMutex<(HashSet<String>, HashSet<String>, usize)>);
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
        state.2 += 1;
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
async fn injected_service_interruptions_recover_and_replay() {
    for point in 1..=4 {
        let dir = tempfile::tempdir().unwrap();
        let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
        let holds = Arc::new(Holds::default());
        let transport = Arc::new(FakeTransport::default());
        let make_service = || {
            Arc::new(
                PublishService::new(
                    index.clone(),
                    holds.clone(),
                    transport.clone(),
                    true,
                    "https://example.invalid".into(),
                )
                .with_account_id("account".into()),
            )
        };
        let service = make_service();
        service.recover().await.unwrap();
        let (mut manifest, mut challenge) = fixture();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as u64;
        manifest.expires_at_ms = now + 100_000;
        challenge.expires_at_ms = manifest.expires_at_ms;
        challenge.external_manifest_sha256 =
            canonical_sha256(&serde_json::to_value(&manifest).unwrap()).unwrap();
        let challenge = service
            .challenges
            .issue(challenge, &ArtifactCapabilities::default(), now)
            .unwrap();
        let snapshot = manifest.snapshot_id.as_str().to_owned();
        service
            .challenges
            .attach_payload(&challenge.approval_id, manifest, "body".into())
            .unwrap();
        if point >= 3 {
            service
                .publish(
                    "initial",
                    "session",
                    &challenge.approval_id,
                    &challenge.challenge_sha256,
                    None,
                    false,
                    false,
                    now + 1,
                )
                .await
                .unwrap();
        }
        service.crash_at.store(point, Ordering::Relaxed);
        let child = service.clone();
        let approval = challenge.approval_id.clone();
        let challenge_hash = challenge.challenge_sha256.clone();
        let child_snapshot = snapshot.clone();
        let task = tokio::spawn(async move {
            if point <= 2 {
                child
                    .publish(
                        "request",
                        "session",
                        &approval,
                        &challenge_hash,
                        None,
                        false,
                        false,
                        now + 1,
                    )
                    .await
            } else {
                child
                    .unpublish_request("request", "account", &child_snapshot)
                    .await
            }
        });
        assert!(task.await.unwrap_err().is_panic());
        drop(service);
        let recovered = make_service();
        recovered.recover().await.unwrap();
        let replay = if point <= 2 {
            recovered
                .publish(
                    "request",
                    "session",
                    &challenge.approval_id,
                    &challenge.challenge_sha256,
                    None,
                    false,
                    false,
                    now + 1,
                )
                .await
        } else {
            recovered
                .unpublish_request("request", "account", &snapshot)
                .await
        };
        if point == 1 {
            assert_eq!(replay.unwrap_err(), "publish_interrupted");
        } else {
            assert_eq!(
                replay.unwrap().state,
                if point == 2 {
                    PublishedSnapshotState::Active
                } else {
                    PublishedSnapshotState::Revoked
                }
            );
        }
        assert_eq!(
            holds.0.lock().unwrap().0.len(),
            usize::from(point == 2),
            "point {point}"
        );
    }
}

#[tokio::test]
async fn replay_after_remote_and_local_commit_boundaries() {
    for kind in ["publish", "unpublish"] {
        for committed in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
            let holds = Arc::new(Holds::default());
            let transport = Arc::new(FakeTransport::default());
            let (mut manifest, challenge) = fixture();
            manifest.expires_at_ms = u64::MAX;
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
                expires_at_ms: u64::MAX,
                published_bytes: 4,
            };
            let args = if kind == "publish" {
                serde_json::json!({"approval":"approval","challenge":"challenge","passcodeSha256":null,"redacted":false,"paths":false})
            } else {
                serde_json::json!(["account", summary.snapshot_id.as_str()])
            };
            let hash = canonical_sha256(&args).unwrap();
            index.begin_request("request", kind, &hash).unwrap();
            index
                .reserve_for_request(
                    "account",
                    "https://example.invalid",
                    "approval",
                    "session",
                    &summary,
                    (kind == "publish").then_some("request"),
                )
                .unwrap();
            holds
                .increment(
                    &summary.artifact_id,
                    &summary.version_id,
                    &PublishService::keys(&summary).0,
                )
                .unwrap();
            transport
                .put(UploadRequest {
                    manifest,
                    body: b"body".to_vec(),
                    passcode: None,
                })
                .await
                .unwrap();
            if kind == "unpublish" || committed {
                summary.state = PublishedSnapshotState::Active;
                summary.url = Some(format!(
                    "https://example.invalid/a/{}",
                    summary.snapshot_id.as_str()
                ));
                index
                    .transition(&summary, PublishedSnapshotState::Pending)
                    .unwrap();
            }
            if kind == "unpublish" {
                index.begin_revocation(&summary, Some("request")).unwrap();
                transport
                    .delete(summary.snapshot_id.as_str())
                    .await
                    .unwrap();
                if committed {
                    holds
                        .release(
                            &summary.artifact_id,
                            &summary.version_id,
                            &PublishService::keys(&summary).1,
                            &PublishService::keys(&summary).0,
                        )
                        .unwrap();
                    summary.state = PublishedSnapshotState::Revoked;
                    index
                        .transition(&summary, PublishedSnapshotState::Revoking)
                        .unwrap();
                }
            }
            let service = PublishService::new(
                index,
                holds.clone(),
                transport,
                true,
                "https://example.invalid".into(),
            )
            .with_account_id("account".into());
            service.recover().await.unwrap();
            let result = if kind == "publish" {
                service
                    .publish(
                        "request",
                        "session",
                        "approval",
                        "challenge",
                        None,
                        false,
                        false,
                        1,
                    )
                    .await
            } else {
                service
                    .unpublish_request("request", "account", summary.snapshot_id.as_str())
                    .await
            };
            if kind == "publish" && !committed {
                assert_eq!(result.unwrap_err(), "publish_interrupted");
            } else {
                let actual = result.unwrap();
                assert_eq!(
                    actual.state,
                    if kind == "publish" {
                        PublishedSnapshotState::Active
                    } else {
                        PublishedSnapshotState::Revoked
                    }
                );
            }
            assert_eq!(
                holds.0.lock().unwrap().0.len(),
                usize::from(kind == "publish" && committed),
                "{kind} {committed}"
            );
        }
    }
}

#[tokio::test]
async fn recovery_replays_associated_terminal_requests() {
    for (kind, target) in [
        ("publish", PublishedSnapshotState::Active),
        ("unpublish", PublishedSnapshotState::Revoked),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
        let holds = Arc::new(Holds::default());
        let transport = Arc::new(FakeTransport::default());
        let (manifest, challenge) = fixture();
        let mut summary = PublishedAppSummary {
            snapshot_id: manifest.snapshot_id,
            artifact_id: manifest.artifact_id,
            version_id: challenge.version_id,
            version: 1,
            title: manifest.title,
            visibility: manifest.visibility,
            state: PublishedSnapshotState::Pending,
            url: None,
            created_at_ms: 1,
            expires_at_ms: u64::MAX,
            published_bytes: 4,
        };
        index
            .reserve(
                "account",
                "https://example.invalid",
                "approval",
                "session",
                &summary,
            )
            .unwrap();
        holds
            .increment(
                &summary.artifact_id,
                &summary.version_id,
                &PublishService::keys(&summary).0,
            )
            .unwrap();
        summary.state = PublishedSnapshotState::Active;
        index
            .transition(&summary, PublishedSnapshotState::Pending)
            .unwrap();
        if target == PublishedSnapshotState::Revoked {
            summary.state = PublishedSnapshotState::Revoking;
            index
                .transition(&summary, PublishedSnapshotState::Active)
                .unwrap();
            summary.state = target;
            index
                .transition(&summary, PublishedSnapshotState::Revoking)
                .unwrap();
        }
        index.begin_request("request", kind, "hash").unwrap();
        let conn = rusqlite::Connection::open(dir.path().join("artifacts/published-index.sqlite"))
            .unwrap();
        conn.execute(
            "UPDATE publish_requests SET snapshot_id=?1 WHERE client_request_id='request'",
            [summary.snapshot_id.as_str()],
        )
        .unwrap();
        drop(conn);
        let service = PublishService::new(
            index.clone(),
            holds.clone(),
            transport,
            true,
            "https://example.invalid".into(),
        )
        .with_account_id("account".into());
        service.recover().await.unwrap();
        let conn = rusqlite::Connection::open(dir.path().join("artifacts/published-index.sqlite"))
            .unwrap();
        let reply: String = conn
            .query_row(
                "SELECT reply_json FROM publish_requests WHERE client_request_id='request'",
                [],
                |row| row.get(0),
            )
            .unwrap();
        let replay: Result<PublishedAppSummary, String> = serde_json::from_str(&reply).unwrap();
        assert_eq!(replay.unwrap(), summary, "{kind}");
        assert_eq!(
            holds.0.lock().unwrap().0.len(),
            usize::from(target == PublishedSnapshotState::Active)
        );
    }
}
#[tokio::test]
async fn failed_upload_and_fence_are_retried_by_maintenance() {
    let dir = tempfile::tempdir().unwrap();
    let holds = Arc::new(Holds::default());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        holds.clone(),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    *transport.fail.lock().await = Some("put_and_fence".into());
    assert!(
        service
            .publish(
                "failure",
                "session",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                None,
                false,
                false,
                1
            )
            .await
            .is_err()
    );
    assert_eq!(holds.0.lock().unwrap().0.len(), 1);
    *transport.fail.lock().await = None;
    service.sweep_expired(1).await.unwrap();
    service.sweep_expired(1).await.unwrap();
    assert!(holds.0.lock().unwrap().0.is_empty());
    assert_eq!(holds.0.lock().unwrap().1.len(), 1);
    assert_eq!(holds.0.lock().unwrap().2, 1);
    assert_eq!(transport.tombstones.lock().await.len(), 1);
}
#[tokio::test]
async fn recovery_at_another_destination_never_revokes_or_releases() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let holds = Arc::new(Holds::default());
    let original = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        holds.clone(),
        original,
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    let row = service
        .publish(
            "publish",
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
    let other = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        holds.clone(),
        other.clone(),
        true,
        "https://other.invalid".into(),
    )
    .with_account_id("account".into());
    service.recover().await.unwrap();
    assert_eq!(
        index
            .by_approval(&challenge.approval_id, "session")
            .unwrap(),
        Some(row.clone())
    );
    let id = row.snapshot_id.as_str();
    assert!(service.unpublish("account", id).await.is_err());
    assert!(service.owner_link("account", id).await.is_err());
    assert!(
        service
            .visibility_request(
                "mismatch",
                "account",
                id,
                ArtifactPublishVisibility::PrivateOwnerOnly,
                None
            )
            .await
            .is_err()
    );
    service.sweep_expired(u64::MAX).await.unwrap();
    assert_eq!(holds.0.lock().unwrap().0.len(), 1);
    assert!(other.tombstones.lock().await.is_empty());
}
#[tokio::test]
async fn ambiguous_visibility_after_remote_commit_is_reconciled() {
    let dir = tempfile::tempdir().unwrap();
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    let row = service
        .publish(
            "pub",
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
    *transport.fail.lock().await = Some("visibility_after_commit".into());
    let updated = service
        .visibility_request(
            "vis",
            "account",
            row.snapshot_id.as_str(),
            ArtifactPublishVisibility::PrivateOwnerOnly,
            None,
        )
        .await
        .unwrap();
    assert_eq!(
        updated.visibility,
        ArtifactPublishVisibility::PrivateOwnerOnly
    );
    assert!(updated.url.is_none());
}
#[tokio::test]
async fn revocation_supersedes_pending_public_visibility() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    let row = service
        .publish(
            "pub",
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
    let id = row.snapshot_id.as_str();
    index.begin_request("vis", "visibility", "hash").unwrap();
    index
        .visibility_intent(id, "vis", ArtifactPublishVisibility::AnyoneWithLink, false)
        .unwrap();
    *transport.fail.lock().await = Some("visibility".into());
    assert_eq!(
        service.unpublish("account", id).await.unwrap().state,
        PublishedSnapshotState::Revoked
    );
    assert!(transport.tombstones.lock().await.contains(id));
    assert!(index.visibility_intents().unwrap().is_empty());
}
#[tokio::test]
async fn failed_visibility_does_not_block_another_snapshots_expiry() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
    service.recover().await.unwrap();
    let mut ids = Vec::new();
    for i in 0..2 {
        let (mut manifest, mut challenge) = fixture();
        manifest.snapshot_id = PublishedSnapshotId::new(format!("pub_{:032x}", i + 10));
        if i == 1 {
            manifest.expires_at_ms = 50_000;
            challenge.expires_at_ms = 50_000;
        }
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
        let row = service
            .publish(
                &format!("pub{i}"),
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
        ids.push(row.snapshot_id.as_str().to_owned());
    }
    index.begin_request("vis", "visibility", "hash").unwrap();
    index
        .visibility_intent(
            &ids[0],
            "vis",
            ArtifactPublishVisibility::PrivateOwnerOnly,
            false,
        )
        .unwrap();
    *transport.fail.lock().await = Some("visibility".into());
    service.sweep_expired(60_000).await.unwrap();
    assert!(transport.tombstones.lock().await.contains(&ids[1]));
    assert_eq!(
        service
            .list("account")
            .unwrap()
            .apps
            .iter()
            .find(|s| s.snapshot_id.as_str() == ids[1])
            .unwrap()
            .state,
        PublishedSnapshotState::Revoked
    );
}
#[tokio::test]
async fn visibility_after_remote_change_is_reconciled_and_replayed() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
    service.recover().await.unwrap();
    let (mut manifest, mut challenge) = fixture();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    manifest.expires_at_ms = now + 60_000;
    challenge.expires_at_ms = manifest.expires_at_ms;
    challenge.external_manifest_sha256 =
        canonical_sha256(&serde_json::to_value(&manifest).unwrap()).unwrap();
    let challenge = service
        .challenges
        .issue(challenge, &ArtifactCapabilities::default(), now)
        .unwrap();
    service
        .challenges
        .attach_payload(&challenge.approval_id, manifest, "body".into())
        .unwrap();
    let row = service
        .publish(
            "publish",
            "session",
            &challenge.approval_id,
            &challenge.challenge_sha256,
            None,
            false,
            false,
            now,
        )
        .await
        .unwrap();
    let id = row.snapshot_id.as_str();
    let target = ArtifactPublishVisibility::PrivateOwnerOnly;
    let args = serde_json::json!(["account", id, target, false]);
    assert_eq!(
        index
            .begin_request("vis", "visibility", &canonical_sha256(&args).unwrap())
            .unwrap(),
        RequestState::New
    );
    index.visibility_intent(id, "vis", target, false).unwrap();
    transport.set_visibility(id, target, None, 1).await.unwrap();
    service.recover().await.unwrap();
    let replay = service
        .visibility_request("vis", "account", id, target, None)
        .await
        .unwrap();
    assert_eq!(replay.visibility, target);
    assert_eq!(
        index
            .by_approval(&challenge.approval_id, "session")
            .unwrap()
            .unwrap(),
        replay
    );
    let args = serde_json::json!([
        "account",
        id,
        ArtifactPublishVisibility::PasscodeProtected,
        index.passcode_fingerprint("12345678")
    ]);
    let hash = canonical_sha256(&args).unwrap();
    assert_eq!(
        index
            .begin_request("passcode", "visibility", &hash)
            .unwrap(),
        RequestState::New
    );
    index
        .visibility_intent(
            id,
            "passcode",
            ArtifactPublishVisibility::PasscodeProtected,
            true,
        )
        .unwrap();
    service.recover().await.unwrap();
    assert_eq!(
        service
            .visibility_request(
                "passcode",
                "account",
                id,
                ArtifactPublishVisibility::PasscodeProtected,
                Some("12345678".into())
            )
            .await
            .unwrap_err(),
        "visibility_failed"
    );
    assert_eq!(
        transport
            .objects
            .lock()
            .await
            .get(id)
            .unwrap()
            .manifest
            .visibility,
        target
    );
}
#[tokio::test]
async fn owner_link_credential_is_not_written_to_replay_ledger() {
    let dir = tempfile::tempdir().unwrap();
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        Arc::new(Holds::default()),
        Arc::new(FakeTransport::default()),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    let row = service
        .publish(
            "publish",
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
    let link = service
        .owner_link_request("open", "account", row.snapshot_id.as_str())
        .await
        .unwrap();
    let conn =
        rusqlite::Connection::open(dir.path().join("artifacts/published-index.sqlite")).unwrap();
    let count: u32 = conn
        .query_row(
            "SELECT count(*) FROM publish_requests WHERE reply_json LIKE ?1",
            [format!("%{}%", link.url)],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(count, 0);
}
#[tokio::test]
async fn review_binds_redacted_body_title_and_metadata_to_the_challenge() {
    let dir = tempfile::tempdir().unwrap();
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        Arc::new(PublishIndex::open(dir.path()).unwrap()),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
    service.recover().await.unwrap();
    let (manifest, challenge) = fixture();
    let secret = "publish-scan-canary-exact-value-12345";
    let _secret = goat2_secret_redaction::register_live_secret_variants(secret).unwrap();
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
    let objects = transport.objects.lock().await;
    let upload = objects.get(published.snapshot_id.as_str()).unwrap();
    assert!(!String::from_utf8_lossy(&upload.body).contains(secret));
    assert!(!upload.manifest.title.contains(secret));
    assert!(!upload.manifest.metadata["key"].contains(secret));
    drop(objects);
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
    let service = Arc::new(
        PublishService::new(
            index,
            holds.clone(),
            transport.clone(),
            true,
            "https://example.invalid".into(),
        )
        .with_account_id("account".into()),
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
    service
        .index
        .require_cleanup(manifest.snapshot_id.as_str())
        .unwrap();
    service.sweep_expired(1).await.unwrap();
    assert_eq!(holds.0.lock().unwrap().0.len(), 1);
    assert!(transport.tombstones.lock().await.is_empty());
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
            .reserve(
                "account",
                "https://example.invalid",
                "approval",
                "session",
                &summary,
            )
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
        )
        .with_account_id("account".into());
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
    let service = Arc::new(
        PublishService::new(
            Arc::new(PublishIndex::open(dir.path()).unwrap()),
            holds,
            transport.clone(),
            true,
            "https://example.invalid".into(),
        )
        .with_account_id("account".into()),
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
    )
    .with_account_id("account".into());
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
    )
    .with_account_id("account".into());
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
    let protected = service
        .visibility_request(
            "protected",
            "account",
            snapshot,
            ArtifactPublishVisibility::PasscodeProtected,
            Some("first-passcode".into()),
        )
        .await
        .unwrap();
    assert_eq!(
        protected,
        service
            .visibility_request(
                "protected",
                "account",
                snapshot,
                ArtifactPublishVisibility::PasscodeProtected,
                Some("first-passcode".into())
            )
            .await
            .unwrap()
    );
    assert_eq!(
        service
            .visibility_request(
                "protected",
                "account",
                snapshot,
                ArtifactPublishVisibility::PasscodeProtected,
                Some("other-passcode".into())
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
    )
    .with_account_id("account".into());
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

#[tokio::test]
async fn failed_public_change_is_not_applied_by_maintenance() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    let row = service
        .publish(
            "pub",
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
    let id = row.snapshot_id.as_str();
    *transport.fail.lock().await = Some("visibility".into());
    assert!(
        service
            .visibility_request(
                "vis",
                "account",
                id,
                ArtifactPublishVisibility::AnyoneWithLink,
                None
            )
            .await
            .is_err()
    );
    *transport.fail.lock().await = None;
    service.sweep_expired(1).await.unwrap();
    assert_eq!(
        transport.snapshot(id).await.unwrap().visibility,
        ArtifactPublishVisibility::PrivateOwnerOnly
    );
    assert!(
        service
            .visibility_request(
                "vis",
                "account",
                id,
                ArtifactPublishVisibility::AnyoneWithLink,
                None
            )
            .await
            .is_err()
    );
}

#[tokio::test]
async fn pending_visibility_does_not_block_fresh_registry_or_revocation() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
    service.recover().await.unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    let mut ids = Vec::new();
    for i in 0..2 {
        let (mut manifest, mut challenge) = fixture();
        manifest.snapshot_id = PublishedSnapshotId::new(format!("pub_{:032x}", i + 10));
        manifest.expires_at_ms = now + 60_000;
        challenge.expires_at_ms = manifest.expires_at_ms;
        challenge.external_manifest_sha256 =
            canonical_sha256(&serde_json::to_value(&manifest).unwrap()).unwrap();
        let challenge = service
            .challenges
            .issue(challenge, &ArtifactCapabilities::default(), now)
            .unwrap();
        service
            .challenges
            .attach_payload(&challenge.approval_id, manifest, "body".into())
            .unwrap();
        let row = service
            .publish(
                &format!("pub{i}"),
                "session",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                None,
                false,
                false,
                now,
            )
            .await
            .unwrap();
        ids.push(row.snapshot_id.as_str().to_owned());
    }
    index.begin_request("vis", "visibility", "hash").unwrap();
    index
        .visibility_intent(
            &ids[0],
            "vis",
            ArtifactPublishVisibility::PrivateOwnerOnly,
            false,
        )
        .unwrap();
    *transport.fail.lock().await = Some("visibility_and_snapshot".into());
    let fresh = Arc::new(
        PublishService::new(
            index.clone(),
            Arc::new(Holds::default()),
            transport.clone(),
            true,
            "https://example.invalid".into(),
        )
        .with_account_id("account".into()),
    );
    super::super::registry::install(dir.path(), fresh.clone())
        .await
        .unwrap();
    let installed = super::super::registry::get(dir.path()).unwrap();
    for id in &ids {
        assert_eq!(
            installed.unpublish("account", id).await.unwrap().state,
            PublishedSnapshotState::Revoked
        );
    }
    super::super::registry::uninstall_if_current(dir.path(), &fresh);
}

#[tokio::test]
async fn unconfirmed_visibility_is_reconciled_by_read_in_both_directions() {
    for (committed, retry, delayed) in [
        (false, false, false),
        (true, false, false),
        (false, true, false),
        (false, false, true),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
        let transport = Arc::new(FakeTransport::default());
        let service = PublishService::new(
            index.clone(),
            Arc::new(Holds::default()),
            transport.clone(),
            true,
            "https://example.invalid".into(),
        )
        .with_account_id("account".into());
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
        let row = service
            .publish(
                "pub",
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
        let id = row.snapshot_id.as_str();
        *transport.fail.lock().await = Some(
            if committed {
                "visibility_after_commit_and_snapshot"
            } else {
                "visibility_and_snapshot"
            }
            .into(),
        );
        assert_eq!(
            service
                .visibility_request(
                    "vis",
                    "account",
                    id,
                    ArtifactPublishVisibility::AnyoneWithLink,
                    None
                )
                .await
                .unwrap_err(),
            "visibility_unconfirmed"
        );
        *transport.fail.lock().await = None;
        transport
            .delayed_after_snapshot
            .store(delayed, std::sync::atomic::Ordering::Release);
        if !retry {
            service.sweep_expired(1).await.unwrap();
        }
        let replay = service
            .visibility_request(
                "vis",
                "account",
                id,
                ArtifactPublishVisibility::AnyoneWithLink,
                None,
            )
            .await;
        if committed || retry || delayed {
            assert_eq!(
                replay.unwrap().visibility,
                ArtifactPublishVisibility::AnyoneWithLink
            );
        } else {
            assert_eq!(replay.unwrap_err(), "visibility_failed");
        }
        if !committed && !retry && !delayed {
            // A request delayed until after reconciliation must be fenced.
            assert!(
                transport
                    .set_visibility(id, ArtifactPublishVisibility::AnyoneWithLink, None, 1)
                    .await
                    .is_err()
            );
        }
        if delayed {
            assert_eq!(
                index.list("account").unwrap()[0].visibility,
                ArtifactPublishVisibility::AnyoneWithLink
            );
        }
        assert_eq!(
            transport.snapshot(id).await.unwrap().visibility,
            if committed || retry || delayed {
                ArtifactPublishVisibility::AnyoneWithLink
            } else {
                ArtifactPublishVisibility::PrivateOwnerOnly
            }
        );
    }
}

#[tokio::test]
async fn ambiguous_passcode_rotation_is_fenced_or_replayed_and_new_request_proceeds() {
    for committed in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
        let transport = Arc::new(FakeTransport::default());
        let service = PublishService::new(
            index.clone(),
            Arc::new(Holds::default()),
            transport.clone(),
            true,
            "https://example.invalid".into(),
        )
        .with_account_id("account".into());
        service.recover().await.unwrap();
        let (mut manifest, mut challenge) = fixture();
        manifest.visibility = ArtifactPublishVisibility::PasscodeProtected;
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
        let row = service
            .publish(
                "pub",
                "session",
                &challenge.approval_id,
                &challenge.challenge_sha256,
                Some("old-password".into()),
                false,
                false,
                1,
            )
            .await
            .unwrap();
        let id = row.snapshot_id.as_str();
        *transport.fail.lock().await = Some(
            if committed {
                "visibility_after_commit_and_snapshot"
            } else {
                "visibility_and_snapshot"
            }
            .into(),
        );
        assert_eq!(
            service
                .visibility_request(
                    "first",
                    "account",
                    id,
                    ArtifactPublishVisibility::PasscodeProtected,
                    Some("new-password".into())
                )
                .await
                .unwrap_err(),
            "visibility_unconfirmed"
        );
        assert_eq!(index.visibility_intents().unwrap()[0].4, 1);
        *transport.fail.lock().await = None;
        service.sweep_expired(1).await.unwrap();
        let replay = service
            .visibility_request(
                "first",
                "account",
                id,
                ArtifactPublishVisibility::PasscodeProtected,
                Some("new-password".into()),
            )
            .await;
        assert_eq!(replay.is_ok(), committed);
        if !committed {
            assert_eq!(replay.unwrap_err(), "visibility_failed");
            assert_eq!(
                transport
                    .set_visibility(
                        id,
                        ArtifactPublishVisibility::PasscodeProtected,
                        Some("late-password".into()),
                        1
                    )
                    .await
                    .unwrap_err(),
                "stale_visibility_change"
            );
        }
        let expected = if committed {
            "new-password"
        } else {
            "old-password"
        };
        assert_eq!(transport.passcodes.lock().await.get(id).unwrap(), expected);
        service
            .visibility_request(
                "second",
                "account",
                id,
                ArtifactPublishVisibility::AnyoneWithLink,
                None,
            )
            .await
            .unwrap();
        assert!(transport.snapshot(id).await.unwrap().seq > 1);
        assert_eq!(
            transport
                .set_visibility(
                    id,
                    ArtifactPublishVisibility::PasscodeProtected,
                    Some("late-password".into()),
                    1
                )
                .await
                .unwrap_err(),
            "stale_visibility_change"
        );
    }
}

#[tokio::test]
async fn delayed_older_visibility_request_cannot_replace_newer_passcode() {
    let transport = Arc::new(FakeTransport::default());
    let (mut manifest, _) = fixture();
    manifest.visibility = ArtifactPublishVisibility::PasscodeProtected;
    let id = manifest.snapshot_id.as_str().to_owned();
    transport
        .put(UploadRequest {
            manifest,
            body: b"body".to_vec(),
            passcode: Some("initial-password".into()),
        })
        .await
        .unwrap();
    transport.pause_visibility.store(true, Ordering::Release);
    let worker = transport.clone();
    let older_id = id.clone();
    let older = tokio::spawn(async move {
        worker
            .set_visibility(
                &older_id,
                ArtifactPublishVisibility::PasscodeProtected,
                Some("older-password".into()),
                1,
            )
            .await
    });
    transport.visibility_started.notified().await;
    transport.pause_visibility.store(false, Ordering::Release);
    transport
        .set_visibility(
            &id,
            ArtifactPublishVisibility::PasscodeProtected,
            Some("newer-password".into()),
            2,
        )
        .await
        .unwrap();
    transport.resume_visibility.notify_one();
    assert_eq!(older.await.unwrap().unwrap_err(), "stale_visibility_change");
    assert_eq!(
        transport.passcodes.lock().await.get(&id).unwrap(),
        "newer-password"
    );
}

#[tokio::test]
async fn fresh_visibility_request_reconciles_pending_intent_first() {
    let dir = tempfile::tempdir().unwrap();
    let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
    let transport = Arc::new(FakeTransport::default());
    let service = PublishService::new(
        index.clone(),
        Arc::new(Holds::default()),
        transport.clone(),
        true,
        "https://example.invalid".into(),
    )
    .with_account_id("account".into());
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
    let row = service
        .publish(
            "pub",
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
    let id = row.snapshot_id.as_str();
    *transport.fail.lock().await = Some("visibility_and_snapshot".into());
    assert_eq!(
        service
            .visibility_request(
                "first",
                "account",
                id,
                ArtifactPublishVisibility::PrivateOwnerOnly,
                None
            )
            .await
            .unwrap_err(),
        "visibility_unconfirmed"
    );
    assert_eq!(
        service
            .visibility_request(
                "second",
                "account",
                id,
                ArtifactPublishVisibility::AnyoneWithLink,
                None
            )
            .await
            .unwrap_err(),
        "visibility_unconfirmed"
    );
    assert_eq!(index.visibility_intents().unwrap().len(), 1);
    *transport.fail.lock().await = None;
    service
        .visibility_request(
            "second",
            "account",
            id,
            ArtifactPublishVisibility::AnyoneWithLink,
            None,
        )
        .await
        .unwrap();
    assert_eq!(
        service
            .visibility_request(
                "first",
                "account",
                id,
                ArtifactPublishVisibility::PrivateOwnerOnly,
                None
            )
            .await
            .unwrap_err(),
        "visibility_failed"
    );
    assert_eq!(transport.snapshot(id).await.unwrap().seq, 3);
}
