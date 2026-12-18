//! Tests for the once-only webhook secret rotation journal (pending_rotations.rs, W2-B09).

use super::*;
use crate::scheduled_tasks::{
    CreateTaskRequest, StoredNotificationPolicy, StoredSchedule, StoredWebhookSignature,
};

fn service(dir: &Path) -> std::sync::Arc<ScheduledTaskService> {
    ScheduledTaskService::open(dir, None).expect("open scheduled tasks")
}

fn webhook_task(svc: &ScheduledTaskService) -> String {
    svc.create_task(CreateTaskRequest {
        project_id: "default".to_owned(),
        title: "Deploy hook".to_owned(),
        prompt: "Check the deploy".to_owned(),
        enabled: true,
        schedule: StoredSchedule::Webhook {
            signature: Some(StoredWebhookSignature {
                header: "x-hub-signature-256".to_owned(),
                prefix: Some("sha256=".to_owned()),
                encoding: Some("hex".to_owned()),
                required: Some(true),
                secret_set: false,
                secret_ref: None,
            }),
            max_delivery_age_minutes: None,
            dedupe: None,
            filters: None,
            allow_checks_without_pull_request: None,
        },
        notification_policy: StoredNotificationPolicy::AllRuns,
        webhook_secret: Some("first-secret".to_owned()),
        ..Default::default()
    })
    .expect("create webhook task")
    .scheduled_task_id
}

fn interval_task(svc: &ScheduledTaskService) -> String {
    svc.create_task(CreateTaskRequest {
        project_id: "default".to_owned(),
        title: "Every minute".to_owned(),
        prompt: "Check".to_owned(),
        enabled: true,
        schedule: StoredSchedule::Interval { every_ms: 60_000 },
        notification_policy: StoredNotificationPolicy::AllRuns,
        ..Default::default()
    })
    .expect("create interval task")
    .scheduled_task_id
}

#[test]
fn rotation_returns_the_secret_once_and_stores_only_its_digest() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = webhook_task(&svc);
    let before = svc.get_task(&id).unwrap().unwrap();

    let out = rotate_webhook_token(dir.path(), &svc, "req-1", &id).unwrap();
    let secret = out.webhook_secret_once.clone().expect("live secret");
    assert!(!out.secret_already_revealed);
    assert_eq!(out.task.webhook_signature.as_deref(), Some("set"));

    let after = svc.get_task(&id).unwrap().unwrap();
    assert_eq!(
        after.webhook_secret_digest,
        Some(digest_webhook_secret(&secret))
    );
    assert_ne!(after.webhook_secret_digest, before.webhook_secret_digest);
    assert_ne!(after.webhook_token, before.webhook_token);

    // The journal holds digests only, owner-only, never the plaintext.
    let path = journal_path(dir.path());
    let raw = std::fs::read_to_string(&path).unwrap();
    assert!(
        !raw.contains(&secret),
        "journal must never hold the plaintext secret"
    );
    assert!(goat2_engine_api::private_fs::is_private(&path).unwrap());
    let entries = pending(dir.path()).unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].old_secret_digest, before.webhook_secret_digest);

    finish(dir.path(), "req-1").unwrap();
    assert!(pending(dir.path()).unwrap().is_empty());
    assert!(!path.exists(), "an empty journal is removed");
}

/// Case B: the host stopped after the routine got the new secret but before the receipt was
/// recorded. The retry finishes without minting a second secret.
#[test]
fn retry_after_the_swap_never_mints_a_second_secret() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = webhook_task(&svc);
    let first = rotate_webhook_token(dir.path(), &svc, "req-b", &id).unwrap();
    let digest = svc.get_task(&id).unwrap().unwrap().webhook_secret_digest;
    // No finish(): the receipt never landed.

    let svc = service(dir.path()); // a restart reopens the store
    let retry = rotate_webhook_token(dir.path(), &svc, "req-b", &id).unwrap();
    assert_eq!(retry.webhook_secret_once, None);
    assert!(retry.secret_already_revealed);
    assert_eq!(
        svc.get_task(&id).unwrap().unwrap().webhook_secret_digest,
        digest
    );
    assert_eq!(retry.task.scheduled_task_id, first.task.scheduled_task_id);
}

/// Case A: the host stopped after journalling but before the routine got the new secret. The
/// orphan entry is dropped and the retry rotates exactly once.
#[test]
fn retry_after_an_orphan_entry_rotates_once() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = webhook_task(&svc);
    let old = svc.get_task(&id).unwrap().unwrap().webhook_secret_digest;
    save(
        &journal_path(dir.path()),
        &[PendingRotation {
            client_request_id: "req-a".to_owned(),
            task_id: id.clone(),
            new_secret_digest: digest_webhook_secret("never-stored"),
            old_secret_digest: old.clone(),
            created_at_ms: now_ms(),
            swapped: false,
        }],
    )
    .unwrap();
    assert_eq!(
        classify(&pending(dir.path()).unwrap()[0], &id, old.as_deref()),
        Recovery::Orphan
    );

    let out = rotate_webhook_token(dir.path(), &svc, "req-a", &id).unwrap();
    let secret = out.webhook_secret_once.expect("the retry rotates");
    let entries = pending(dir.path()).unwrap();
    assert_eq!(entries.len(), 1, "the orphan is replaced, not kept");
    assert_eq!(entries[0].new_secret_digest, digest_webhook_secret(&secret));
    assert_eq!(
        svc.get_task(&id).unwrap().unwrap().webhook_secret_digest,
        Some(digest_webhook_secret(&secret))
    );
}

#[test]
fn a_task_without_a_webhook_trigger_is_refused_and_nothing_is_journalled() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = interval_task(&svc);
    let err = rotate_webhook_token(dir.path(), &svc, "req-i", &id).unwrap_err();
    assert!(matches!(
        err,
        RotateError::Schedule(ScheduleError::InvalidRequest(_))
    ));
    let err = rotate_webhook_token(dir.path(), &svc, "req-n", "sched_missing").unwrap_err();
    assert!(matches!(
        err,
        RotateError::Schedule(ScheduleError::NotFound(_))
    ));
    assert!(pending(dir.path()).unwrap().is_empty());
}

#[test]
fn an_unreadable_journal_fails_closed_without_rotating() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = webhook_task(&svc);
    let before = svc.get_task(&id).unwrap().unwrap().webhook_secret_digest;
    let path = journal_path(dir.path());
    goat2_engine_api::private_fs::create_private_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, b"not json").unwrap();
    let err = rotate_webhook_token(dir.path(), &svc, "req-x", &id).unwrap_err();
    assert!(matches!(err, RotateError::Journal));
    assert_eq!(
        svc.get_task(&id).unwrap().unwrap().webhook_secret_digest,
        before
    );
}

#[test]
fn debug_output_never_shows_the_secret_or_digests() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = webhook_task(&svc);
    let out = rotate_webhook_token(dir.path(), &svc, "req-d", &id).unwrap();
    let secret = out.webhook_secret_once.clone().unwrap();
    assert!(!format!("{out:?}").contains(&secret));
    let entry = &pending(dir.path()).unwrap()[0];
    assert!(!format!("{entry:?}").contains(&entry.new_secret_digest));
    let scrubbed = out.scrubbed();
    assert_eq!(scrubbed.webhook_secret_once, None);
    assert!(scrubbed.secret_already_revealed);
}

/// Review r1 P1-3: request A rotated and stopped before its receipt; request B then rotates the
/// same routine. A's retry must still answer without a secret and must not undo B's secret.
#[test]
fn a_later_rotation_keeps_an_earlier_unreceipted_swap_from_minting_again() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let id = webhook_task(&svc);
    rotate_webhook_token(dir.path(), &svc, "req-a", &id).unwrap(); // A: swapped, no finish()
    let b = rotate_webhook_token(dir.path(), &svc, "req-b", &id).unwrap();
    let b_secret = b.webhook_secret_once.expect("B mints");
    let after_b = svc.get_task(&id).unwrap().unwrap().webhook_secret_digest;
    assert_eq!(after_b, Some(digest_webhook_secret(&b_secret)));
    let kept = pending(dir.path()).unwrap();
    assert!(
        kept.iter()
            .any(|e| e.client_request_id == "req-a" && e.swapped),
        "A's entry stays, marked swapped"
    );

    let retry_a = rotate_webhook_token(dir.path(), &svc, "req-a", &id).unwrap();
    assert_eq!(retry_a.webhook_secret_once, None);
    assert!(retry_a.secret_already_revealed);
    assert_eq!(
        svc.get_task(&id).unwrap().unwrap().webhook_secret_digest,
        after_b,
        "A's retry never replaces B's secret"
    );
}

/// Review r2 P1-3: a request id whose rotation of routine A swapped but never got its receipt is
/// refused on routine B (an idempotency conflict), and A's entry stays for A's own retry.
#[test]
fn a_reused_request_id_on_another_routine_is_refused_and_rotates_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let a = webhook_task(&svc);
    let b = webhook_task(&svc);
    rotate_webhook_token(dir.path(), &svc, "req-x", &a).unwrap(); // swapped, no finish()
    let b_before = svc.get_task(&b).unwrap().unwrap().webhook_secret_digest;
    let err = rotate_webhook_token(dir.path(), &svc, "req-x", &b).unwrap_err();
    assert!(matches!(err, RotateError::ConflictingRequest));
    assert_eq!(
        svc.get_task(&b).unwrap().unwrap().webhook_secret_digest,
        b_before
    );
    let kept = pending(dir.path()).unwrap();
    assert!(
        kept.iter()
            .any(|e| e.client_request_id == "req-x" && e.task_id == a)
    );
    let retry_a = rotate_webhook_token(dir.path(), &svc, "req-x", &a).unwrap();
    assert_eq!(retry_a.webhook_secret_once, None);
    assert!(retry_a.secret_already_revealed);
}

/// Review r4 P1: ownership is checked before the routine is looked up, so a missing or non-webhook
/// target under another routine's pending request id is a conflict too.
#[test]
fn a_reused_request_id_conflicts_before_any_lookup() {
    let dir = tempfile::tempdir().unwrap();
    let svc = service(dir.path());
    let a = webhook_task(&svc);
    let interval = interval_task(&svc);
    rotate_webhook_token(dir.path(), &svc, "req-y", &a).unwrap(); // swapped, no finish()
    for target in [interval.as_str(), "sched_missing"] {
        let err = rotate_webhook_token(dir.path(), &svc, "req-y", target).unwrap_err();
        assert!(
            matches!(err, RotateError::ConflictingRequest),
            "{target}: {err:?}"
        );
        let refused = rotate_command(dir.path(), &svc, "req-y", target).unwrap_err();
        assert_eq!(refused.reason, "idempotency_conflict", "{target}");
    }
    let blank = rotate_command(dir.path(), &svc, "req-y", " ").unwrap_err();
    assert_eq!(blank.reason, "idempotency_conflict");
}
