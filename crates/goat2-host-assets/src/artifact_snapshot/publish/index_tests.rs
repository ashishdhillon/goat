use super::*;
use goat2_contracts::{
    ArtifactId, ArtifactPublishVisibility, ArtifactVersionId, PublishedSnapshotId,
};
#[test]
fn replay_key_is_stable_and_restricts_access() {
    let dir = tempfile::tempdir().unwrap();
    let index = PublishIndex::open(dir.path()).unwrap();
    let fingerprint = index.passcode_fingerprint("first-passcode");
    assert_ne!(fingerprint, index.passcode_fingerprint("other-passcode"));
    drop(index);
    let reopened = PublishIndex::open(dir.path()).unwrap();
    assert_eq!(fingerprint, reopened.passcode_fingerprint("first-passcode"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let metadata = std::fs::metadata(dir.path().join("artifacts/publish-replay.key")).unwrap();
        assert_eq!(metadata.permissions().mode() & 0o777, 0o600);
    }
}
fn row() -> PublishedAppSummary {
    PublishedAppSummary {
        snapshot_id: PublishedSnapshotId::new("pub_11111111111111111111111111111111"),
        artifact_id: ArtifactId::new("art_11111111111111111111111111111111"),
        version_id: ArtifactVersionId::new("artv_11111111111111111111111111111111"),
        version: 1,
        title: "safe".into(),
        visibility: ArtifactPublishVisibility::AnyoneWithLink,
        state: PublishedSnapshotState::Pending,
        url: None,
        created_at_ms: 1,
        expires_at_ms: 2,
        published_bytes: 10,
    }
}
#[test]
fn visibility_sequence_survives_restart_and_barriers_consume_numbers() {
    let dir = tempfile::tempdir().unwrap();
    let index = PublishIndex::open(dir.path()).unwrap();
    let mut summary = row();
    index
        .reserve(
            "a",
            "https://example.invalid",
            "approval",
            "session",
            &summary,
        )
        .unwrap();
    summary.state = PublishedSnapshotState::Active;
    index
        .transition(&summary, PublishedSnapshotState::Pending)
        .unwrap();
    let id = summary.snapshot_id.as_str();
    index.begin_request("one", "visibility", "hash").unwrap();
    assert_eq!(
        index
            .visibility_intent(id, "one", ArtifactPublishVisibility::AnyoneWithLink, false)
            .unwrap(),
        1
    );
    drop(index);
    let index = PublishIndex::open(dir.path()).unwrap();
    assert_eq!(index.visibility_intents().unwrap()[0].4, 1);
    index
        .fail_visibility(&summary, "one", "visibility_failed", 2)
        .unwrap();
    index.begin_request("two", "visibility", "hash").unwrap();
    assert_eq!(
        index
            .visibility_intent(id, "two", ArtifactPublishVisibility::AnyoneWithLink, false)
            .unwrap(),
        3
    );
}
#[test]
fn upgrades_legacy_snapshot_index_with_cleanup_marker() {
    let dir = tempfile::tempdir().unwrap();
    let artifacts = dir.path().join("artifacts");
    std::fs::create_dir(&artifacts).unwrap();
    let conn = Connection::open(artifacts.join("published-index.sqlite")).unwrap();
    conn.execute_batch("CREATE TABLE snapshots (snapshot_id TEXT PRIMARY KEY, approval_id TEXT UNIQUE NOT NULL, account_id TEXT NOT NULL, owner_session_id TEXT NOT NULL, state TEXT NOT NULL, bytes INTEGER NOT NULL, summary_json TEXT NOT NULL);").unwrap();
    let legacy = row();
    conn.execute(
        "INSERT INTO snapshots VALUES (?1,'legacy','account','session','pending',10,?2)",
        params![
            legacy.snapshot_id.as_str(),
            serde_json::to_string(&legacy).unwrap()
        ],
    )
    .unwrap();
    drop(conn);
    let index = PublishIndex::open(dir.path()).unwrap();
    let seq: i64 = index
        .conn
        .lock()
        .unwrap()
        .query_row(
            "SELECT visibility_seq FROM snapshots WHERE snapshot_id=?1",
            [legacy.snapshot_id.as_str()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(seq, 0);
    assert!(
        !index
            .matches_destination(
                legacy.snapshot_id.as_str(),
                "account",
                "https://example.invalid"
            )
            .unwrap()
    );
    let mut s = row();
    s.snapshot_id = PublishedSnapshotId::new("pub_22222222222222222222222222222222");
    index
        .reserve(
            "account",
            "https://example.invalid",
            "approval",
            "session",
            &s,
        )
        .unwrap();
    assert!(!index.needs_cleanup(s.snapshot_id.as_str()).unwrap());
    index.require_cleanup(s.snapshot_id.as_str()).unwrap();
    drop(index);
    assert!(
        PublishIndex::open(dir.path())
            .unwrap()
            .needs_cleanup(s.snapshot_id.as_str())
            .unwrap()
    );
}
#[test]
fn interrupted_replay_key_creation_recovers_without_rows() {
    let dir = tempfile::tempdir().unwrap();
    let artifacts = dir.path().join("artifacts");
    std::fs::create_dir_all(&artifacts).unwrap();
    std::fs::write(artifacts.join("publish-replay.key.partial"), b"partial").unwrap();
    std::fs::write(artifacts.join("publish-replay.key"), b"partial").unwrap();
    let index = PublishIndex::open(dir.path()).unwrap();
    let fingerprint = index.passcode_fingerprint("secret");
    drop(index);
    assert_eq!(
        PublishIndex::open(dir.path())
            .unwrap()
            .passcode_fingerprint("secret"),
        fingerprint
    );
}
#[test]
fn replay_key_preserved_and_corrupt_key_with_rows_fails_closed() {
    let dir = tempfile::tempdir().unwrap();
    let index = PublishIndex::open(dir.path()).unwrap();
    let before = index.passcode_fingerprint("secret");
    index
        .reserve(
            "a",
            "https://example.invalid",
            "approval",
            "session",
            &row(),
        )
        .unwrap();
    drop(index);
    assert_eq!(
        PublishIndex::open(dir.path())
            .unwrap()
            .passcode_fingerprint("secret"),
        before
    );
    std::fs::write(dir.path().join("artifacts/publish-replay.key"), b"partial").unwrap();
    assert!(
        matches!(PublishIndex::open(dir.path()), Err(error) if error == "publish_replay_key_corrupt")
    );
}
#[test]
fn quota_state_machine_and_request_replay_are_durable() {
    let dir = tempfile::tempdir().unwrap();
    let index = PublishIndex::open(dir.path()).unwrap();
    let mut s = row();
    index
        .reserve("a", "https://example.invalid", "approval", "session", &s)
        .unwrap();
    assert_eq!(index.quota("a").unwrap().apps, 1);
    assert!(
        index
            .reserve("a", "https://example.invalid", "approval", "session", &s)
            .is_err()
    );
    s.state = PublishedSnapshotState::Revoking;
    assert!(
        index
            .transition(&s, PublishedSnapshotState::Pending)
            .is_err()
    );
    s.state = PublishedSnapshotState::Active;
    index
        .transition(&s, PublishedSnapshotState::Pending)
        .unwrap();
    s.state = PublishedSnapshotState::Revoked;
    assert!(
        index
            .transition(&s, PublishedSnapshotState::Active)
            .is_err()
    );
    s.state = PublishedSnapshotState::Revoking;
    index
        .transition(&s, PublishedSnapshotState::Active)
        .unwrap();
    assert_eq!(index.quota("a").unwrap().apps, 1);
    s.state = PublishedSnapshotState::Revoked;
    index
        .transition(&s, PublishedSnapshotState::Revoking)
        .unwrap();
    assert_eq!(index.quota("a").unwrap().apps, 0);
    assert_eq!(
        index.begin_request("request", "publish", "hash").unwrap(),
        RequestState::New
    );
    assert_eq!(
        index.begin_request("request", "publish", "hash").unwrap(),
        RequestState::InFlight
    );
    assert!(
        index
            .begin_request("request", "publish", "different")
            .is_err()
    );
    index.finish_request("request", "reply").unwrap();
    drop(index);
    let index = PublishIndex::open(dir.path()).unwrap();
    assert_eq!(
        index.begin_request("request", "publish", "hash").unwrap(),
        RequestState::Done("reply".into())
    );
    assert_eq!(index.by_approval("approval", "other").unwrap(), None);
    assert_eq!(index.by_approval("approval", "session").unwrap(), Some(s));
}
