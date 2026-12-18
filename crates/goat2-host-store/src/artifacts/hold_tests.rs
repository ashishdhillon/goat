use super::tests::{config, create_req, open};
use super::*;

fn count(store: &ArtifactStore) -> i64 {
    store
        .writer()
        .query_row("SELECT hold_count FROM artifact_versions", [], |r| r.get(0))
        .unwrap()
}

#[test]
fn journal_replays_and_release_is_permanent() {
    let dir = tempfile::tempdir().unwrap();
    let store = open(dir.path());
    let created = store.create(create_req("hold", "body")).unwrap();
    let id = &created.artifact.artifact_id;
    let version = &created.version.version_id;
    assert!(!store.increment_hold(id, version, "hold").unwrap());
    assert!(store.increment_hold(id, version, "hold").unwrap());
    assert_eq!(count(&store), 1);
    assert!(!store.release_hold(id, version, "release", "hold").unwrap());
    assert!(store.release_hold(id, version, "release", "hold").unwrap());
    assert_eq!(count(&store), 0);
    assert!(store.increment_hold(id, version, "hold").is_err());
    assert!(
        !store
            .release_hold(id, version, "release2", "never")
            .unwrap()
    );
    assert!(store.increment_hold(id, version, "never").is_err());
    assert!(store.release_hold(id, version, "other", "hold").is_err());
}

#[test]
fn journal_and_count_rollback_together_on_crash() {
    let dir = tempfile::tempdir().unwrap();
    let store = open(dir.path());
    let created = store.create(create_req("hold", "body")).unwrap();
    drop(store);
    let mut cfg = config(dir.path());
    cfg.fail = Some(Arc::new(|p| {
        if p == FailPoint::HoldBeforeCount {
            FailAction::Crash
        } else {
            FailAction::Continue
        }
    }));
    let store = ArtifactStore::open(cfg).unwrap().0;
    assert!(
        store
            .increment_hold(
                &created.artifact.artifact_id,
                &created.version.version_id,
                "hold"
            )
            .is_err()
    );
    assert_eq!(count(&store), 0);
    drop(store);
    let store = open(dir.path());
    assert!(
        !store
            .increment_hold(
                &created.artifact.artifact_id,
                &created.version.version_id,
                "hold"
            )
            .unwrap()
    );
    assert_eq!(count(&store), 1);
}

#[test]
fn release_crash_rolls_back_journal_and_count() {
    let dir = tempfile::tempdir().unwrap();
    let store = open(dir.path());
    let created = store.create(create_req("hold", "body")).unwrap();
    store
        .increment_hold(
            &created.artifact.artifact_id,
            &created.version.version_id,
            "hold",
        )
        .unwrap();
    drop(store);
    let mut cfg = config(dir.path());
    cfg.fail = Some(Arc::new(|p| {
        if p == FailPoint::HoldBeforeCount {
            FailAction::Crash
        } else {
            FailAction::Continue
        }
    }));
    let store = ArtifactStore::open(cfg).unwrap().0;
    assert!(
        store
            .release_hold(
                &created.artifact.artifact_id,
                &created.version.version_id,
                "release",
                "hold"
            )
            .is_err()
    );
    assert_eq!(count(&store), 1);
    drop(store);
    let store = open(dir.path());
    assert!(
        !store
            .release_hold(
                &created.artifact.artifact_id,
                &created.version.version_id,
                "release",
                "hold"
            )
            .unwrap()
    );
    assert_eq!(count(&store), 0);
}
