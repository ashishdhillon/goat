use super::*;
use crate::rpc::RemoteWorkKind;
use goat2_contracts::RuntimeMode;

fn binding(node: &str, origin: &str, epoch: u64) -> RemoteOriginBinding {
    RemoteOriginBinding {
        thread_id: ThreadId::new("child"),
        origin_peer_node_id: node.into(),
        scope_epoch: epoch,
        origin_peer_name: "hub".into(),
        origin_thread_id: ThreadId::new(origin),
        origin_thread_title: None,
        correlation_id: "corr".into(),
        notify_on_completion: false,
        report_delivery: Default::default(),
        work_kind: RemoteWorkKind::Launch,
        runtime_mode_ceiling: RuntimeMode::FullAccess,
        next_report_seq: 0,
        report_receipts: HashMap::new(),
        created_at: "now".into(),
        completion_seq: None,
        personal_origin: false,
    }
}

fn ledger(epoch: u64) -> HashMap<String, RemoteOriginBinding> {
    HashMap::from([("child".to_owned(), binding("old-hub", "origin-old", epoch))])
}

fn notice(old_epoch: u64, new_epoch: u64) -> RebindOriginNotice {
    RebindOriginNotice::new(
        "cluster-a",
        "old-hub",
        "new-hub",
        old_epoch,
        new_epoch,
        ThreadId::new("child"),
        "corr",
        (ThreadId::new("origin-old"), ThreadId::new("origin-new")),
    )
}

#[test]
fn the_old_hub_rebinds_a_live_binding_to_a_strictly_newer_epoch() {
    let mut bindings = ledger(0);
    assert_eq!(
        apply_rebind(&mut bindings, "old-hub", true, &notice(1, 2)),
        Ok(RebindOutcome::Applied)
    );
    let b = &bindings["child"];
    assert_eq!(
        (
            b.origin_peer_node_id.as_str(),
            b.origin_thread_id.as_str(),
            b.scope_epoch
        ),
        ("new-hub", "origin-new", 2)
    );
    // The resend after a lost answer replays; the old Hub no longer owns the binding otherwise.
    assert_eq!(
        apply_rebind(&mut bindings, "old-hub", true, &notice(1, 2)),
        Ok(RebindOutcome::Replay)
    );
    // The existing wake check now names only the new Hub.
    assert!(crate::rpc::launched_by(
        bindings.values(),
        "new-hub",
        &ThreadId::new("child")
    ));
    assert!(!crate::rpc::launched_by(
        bindings.values(),
        "old-hub",
        &ThreadId::new("child")
    ));
}

#[test]
fn a_notice_from_anyone_but_the_bound_old_hub_is_refused() {
    let mut bindings = ledger(0);
    assert_eq!(
        apply_rebind(&mut bindings, "new-hub", true, &notice(1, 2)),
        Err(RebindRefusal::WrongSender)
    );
    assert_eq!(
        apply_rebind(&mut bindings, "stranger", true, &notice(1, 2)),
        Err(RebindRefusal::WrongSender)
    );
    assert_eq!(
        apply_rebind(&mut bindings, "old-hub", false, &notice(1, 2)),
        Err(RebindRefusal::NotPermitted)
    );
    assert_eq!(bindings["child"].origin_peer_node_id, "old-hub");
}

#[test]
fn a_tampered_stale_or_unbound_notice_is_refused() {
    let mut tampered = notice(1, 2);
    tampered.new_hub_node_id = "evil".into();
    assert_eq!(
        apply_rebind(&mut ledger(0), "old-hub", true, &tampered),
        Err(RebindRefusal::Invalid)
    );
    assert_eq!(
        apply_rebind(&mut ledger(2), "old-hub", true, &notice(1, 2)),
        Err(RebindRefusal::StaleEpoch)
    );
    assert_eq!(
        apply_rebind(&mut ledger(5), "old-hub", true, &notice(4, 5)),
        Err(RebindRefusal::StaleEpoch)
    );
    assert_eq!(
        apply_rebind(&mut HashMap::new(), "old-hub", true, &notice(1, 2)),
        Err(RebindRefusal::NoBinding)
    );
    let mut other_corr = notice(1, 2);
    other_corr.correlation_id = "other".into();
    other_corr.digest = other_corr.canonical_digest();
    assert_eq!(
        apply_rebind(&mut ledger(0), "old-hub", true, &other_corr),
        Err(RebindRefusal::NoBinding)
    );
    let mut other_origin = notice(1, 2);
    other_origin.old_origin_thread_id = ThreadId::new("someone-else");
    other_origin.digest = other_origin.canonical_digest();
    assert_eq!(
        apply_rebind(&mut ledger(0), "old-hub", true, &other_origin),
        Err(RebindRefusal::NoBinding)
    );
    // Not newer than its own old epoch.
    assert!(
        !RebindOriginNotice::new(
            "c",
            "a",
            "b",
            3,
            3,
            ThreadId::new("t"),
            "k",
            (ThreadId::new("x"), ThreadId::new("y"))
        )
        .well_formed()
    );
}

#[test]
fn the_outbox_keeps_notices_across_restarts_until_answered() {
    let dir = tempfile::tempdir().expect("tempdir");
    let entry = RebindOutboxEntry {
        operation: "op-1".into(),
        target_node_id: "child-node".into(),
        notice: notice(1, 2),
        attempts: 0,
        next_at_ms: 0,
    };
    RebindOutbox::at(dir.path())
        .enqueue(vec![entry.clone(), entry.clone()])
        .expect("enqueue");
    // A fresh handle reads what the first one wrote.
    let outbox = RebindOutbox::at(dir.path());
    assert_eq!(outbox.due(0).expect("due").len(), 1);
    outbox
        .retry_later(&entry.notice.digest, 1_000)
        .expect("retry");
    assert!(outbox.due(1_000).expect("due").is_empty());
    assert_eq!(outbox.due(1_000 + FIRST_RETRY_MS).expect("due").len(), 1);
    outbox.remove(&entry.notice.digest).expect("remove");
    assert!(
        RebindOutbox::at(dir.path())
            .entries()
            .expect("entries")
            .is_empty()
    );
}

#[test]
fn the_outbox_refuses_more_than_its_bound() {
    let dir = tempfile::tempdir().expect("tempdir");
    let many: Vec<_> = (0..=MAX_REBIND_OUTBOX as u64)
        .map(|i| RebindOutboxEntry {
            operation: "op".into(),
            target_node_id: "n".into(),
            notice: notice(i + 1, i + 2),
            attempts: 0,
            next_at_ms: 0,
        })
        .collect();
    assert!(RebindOutbox::at(dir.path()).enqueue(many).is_err());
    assert!(
        RebindOutbox::at(dir.path())
            .entries()
            .expect("entries")
            .is_empty()
    );
}

#[test]
fn the_rebind_frame_round_trips_and_refuses_extra_fields() {
    let body = crate::rpc::PeerRpcBody::RebindOrigin {
        notice: notice(1, 2),
    };
    let mut value = serde_json::to_value(&body).expect("encode");
    assert_eq!(value["op"], "rebind_origin");
    let back: crate::rpc::PeerRpcBody = serde_json::from_value(value.clone()).expect("decode");
    assert!(
        matches!(back, crate::rpc::PeerRpcBody::RebindOrigin { notice: n } if n == notice(1, 2))
    );
    value["notice"]["signedBy"] = "x".into();
    assert!(serde_json::from_value::<crate::rpc::PeerRpcBody>(value).is_err());
}
