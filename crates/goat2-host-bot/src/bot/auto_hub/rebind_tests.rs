use super::*;
use goat2_host_peer::rebind::RebindOutboxEntry;

fn hub(generation: u64, owner: &str, publication: Option<(&str, bool)>) -> HubState {
    serde_json::from_value(serde_json::json!({
        "v": 1, "generation": generation, "rosterRevision": 1, "owner": owner,
        "roster": {}, "tombstones": {}, "main": "", "reservations": {}, "revision": 1,
        "dirty": null, "clean": null, "transfer": null,
        "grant": null, "assignment": null, "pinned": false,
        "publication": publication.map(|(op, installed)| serde_json::json!({
            "operation": op, "digest": "dg", "installed": installed
        })),
        "cancelled": []
    }))
    .expect("hub state")
}

fn entry(op: &str, new_hub: &str) -> RebindOutboxEntry {
    RebindOutboxEntry {
        operation: op.into(),
        target_node_id: "child-machine".into(),
        notice: RebindOriginNotice::new(
            "hub:x",
            "old",
            new_hub,
            4,
            5,
            ThreadId::new("child"),
            "corr",
            (
                ThreadId::new("origin"),
                super::super::archive::moved_thread(op, "dg", &ThreadId::new("origin")),
            ),
        ),
        attempts: 0,
        next_at_ms: 0,
    }
}

#[test]
fn only_the_next_installed_generation_is_this_machines_move() {
    assert_eq!(
        ownership(&hub(4, "old", None), "old", None),
        Ownership::Owns(4)
    );
    assert_eq!(
        ownership(&hub(5, "new", Some(("op1", false))), "old", Some(4)),
        Ownership::Wait
    );
    assert_eq!(
        ownership(&hub(5, "new", Some(("op1", true))), "old", Some(4)),
        Ownership::MovedAway
    );
    assert_eq!(
        ownership(&hub(7, "third", Some(("op3", true))), "old", Some(4)),
        Ownership::Missed
    );
    // Never owned (or already handled): nothing.
    assert_eq!(
        ownership(&hub(5, "new", Some(("op1", true))), "old", None),
        Ownership::Wait
    );
}

#[test]
fn a_notice_is_sent_only_while_its_exact_move_is_installed() {
    assert_eq!(
        due(&entry("op1", "new"), &hub(5, "new", Some(("op1", false)))),
        Due::Wait
    );
    assert_eq!(
        due(&entry("op1", "new"), &hub(5, "new", Some(("op1", true)))),
        Due::Send
    );
    // Superseded (another move published) or the Hub went elsewhere: never redirect the child.
    assert_eq!(
        due(&entry("op1", "new"), &hub(6, "third", Some(("op2", true)))),
        Due::Drop
    );
    assert_eq!(
        due(&entry("op1", "new"), &hub(5, "other", Some(("op1", true)))),
        Due::Drop
    );
}

#[test]
fn the_renamed_origin_is_the_name_the_destination_installs() {
    let moved = super::super::archive::moved_thread("op1", "dg", &ThreadId::new("origin"));
    let op_key = super::super::archive::install_key_hash("op1", "dg");
    assert_eq!(
        moved.as_str(),
        super::super::archive::local("thr", &op_key, "origin")
    );
    assert_eq!(entry("op1", "new").notice.new_origin_thread_id, moved);
}

fn record(origin: &str, correlation: &str) -> DispatchedThread {
    DispatchedThread {
        correlation_id: correlation.into(),
        origin_thread_id: ThreadId::new(origin),
        remote_peer_node_id: "child-machine".into(),
        remote_peer_name: "child-machine".into(),
        remote_thread_id: Some(ThreadId::new(format!("thr_child_{correlation}"))),
        remote_device_id: None,
        work_kind: goat2_host_peer::rpc::RemoteWorkKind::Launch,
        notify_on_completion: false,
        report_delivery: goat2_host_api::ReportDeliveryMode::Wake,
        created_at: "2026-12-18T00:00:00Z".into(),
        caller_runtime_ceiling: None,
    }
}

fn put(host: &Host, d: DispatchedThread) {
    let svc = host.remote_dispatch();
    let mut state = svc.state.lock().unwrap();
    state
        .persisted
        .dispatched
        .insert(d.correlation_id.clone(), d);
}

#[tokio::test]
async fn the_old_hub_rebinds_exactly_what_the_published_copy_carried() {
    let (_dir, host) = crate::bot::auto_hub::archive::boards::tests::desk().await;
    put(&host, record("thr_conv_a", "carried"));
    put(&host, record("thr_conv_b", "not-carried"));
    note_export(&host, "dg", vec!["carried".into()]).unwrap();
    prepare(&host, &hub(4, "old", None), "old", "cluster").unwrap();
    prepare(&host, &hub(5, "new", Some(("op1", true))), "old", "cluster").unwrap();
    let queued = RebindOutbox::at(&host.options().data_dir)
        .entries()
        .unwrap();
    assert_eq!(queued.len(), 1);
    let n = &queued[0].notice;
    assert_eq!(n.correlation_id, "carried");
    assert_eq!((n.old_hub_epoch, n.new_hub_epoch), (4, 5));
    assert_eq!(
        n.new_origin_thread_id,
        super::super::archive::moved_thread("op1", "dg", &ThreadId::new("thr_conv_a"))
    );
    // Handled once: a later tick queues nothing more.
    prepare(&host, &hub(5, "new", Some(("op1", true))), "old", "cluster").unwrap();
    assert_eq!(
        RebindOutbox::at(&host.options().data_dir)
            .entries()
            .unwrap()
            .len(),
        1
    );
    host.shutdown().await;
}

#[tokio::test]
async fn an_adoption_of_another_seal_rebinds_nothing_of_ours() {
    let (_dir, host) = crate::bot::auto_hub::archive::boards::tests::desk().await;
    put(&host, record("thr_conv_a", "carried"));
    note_export(&host, "some-other-digest", vec!["carried".into()]).unwrap();
    prepare(&host, &hub(4, "old", None), "old", "cluster").unwrap();
    prepare(&host, &hub(5, "new", Some(("op1", true))), "old", "cluster").unwrap();
    assert!(
        RebindOutbox::at(&host.options().data_dir)
            .entries()
            .unwrap()
            .is_empty()
    );
    host.shutdown().await;
}

/// A carried record for a dispatch already here (the Hub moving back) keeps the stricter ceiling
/// and the unwatch recorded here, under the conversation's new name. A record here without ceiling
/// evidence leaves the merged one without it, so its board calls stay refused.
#[tokio::test]
async fn a_carried_record_keeps_the_stricter_ceiling_and_unwatch_already_here() {
    use goat2_contracts::RuntimeMode;
    let (_dir, host) = crate::bot::auto_hub::archive::boards::tests::desk().await;
    let mut here = record("thr_old_name", "same");
    here.caller_runtime_ceiling = Some(RuntimeMode::ApprovalRequired);
    put(&host, here);
    put(&host, record("thr_old_legacy", "legacy"));
    host.remote_dispatch()
        .state
        .lock()
        .unwrap()
        .persisted
        .unwatched_dispatches
        .insert("same".into());
    let carried = |correlation: &str| {
        let mut d = record("thr_conv_a", correlation);
        d.caller_runtime_ceiling = Some(RuntimeMode::FullAccess);
        d.notify_on_completion = true;
        serde_json::to_value(d).unwrap()
    };
    let map: Mapping = serde_json::from_value(serde_json::json!({
        "roster": {}, "bots": {}, "threads": {"thr_conv_a": "thr_moved_a"}
    }))
    .unwrap();
    install_carried(&host, &[carried("same"), carried("legacy")], &map).unwrap();
    let (same, legacy) = {
        let svc = host.remote_dispatch();
        let state = svc.state.lock().unwrap();
        let d = &state.persisted.dispatched;
        (d["same"].clone(), d["legacy"].clone())
    };
    assert_eq!(same.origin_thread_id, ThreadId::new("thr_moved_a"));
    assert_eq!(
        same.caller_runtime_ceiling,
        Some(RuntimeMode::ApprovalRequired)
    );
    assert!(!same.notify_on_completion);
    assert_eq!(legacy.origin_thread_id, ThreadId::new("thr_moved_a"));
    assert_eq!(legacy.caller_runtime_ceiling, None);
    host.shutdown().await;
}
