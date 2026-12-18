use super::*;
use goat2_host_peer::rebind::RebindOutboxEntry;

fn hub(
    generation: u64,
    owner: &str,
    publication: Option<(&str, bool)>,
    transfer: Option<&str>,
) -> HubState {
    serde_json::from_value(serde_json::json!({
        "v": 1, "generation": generation, "rosterRevision": 1, "owner": owner,
        "roster": {}, "tombstones": {}, "main": "", "reservations": {}, "revision": 1,
        "dirty": null, "clean": null,
        "transfer": transfer.map(|op| serde_json::json!({
            "generation": generation, "rosterRevision": 1, "operation": op,
            "source": "old", "target": "new", "pin": false
        })),
        "grant": null, "assignment": null, "pinned": false,
        "publication": publication.map(|(op, installed)| serde_json::json!({
            "operation": op, "digest": "d", "installed": installed
        })),
        "cancelled": []
    }))
    .expect("hub state")
}

fn entry(op: &str, new_epoch: u64) -> RebindOutboxEntry {
    RebindOutboxEntry {
        operation: op.into(),
        target_node_id: "child-machine".into(),
        notice: RebindOriginNotice::new(
            "hub:x",
            "old",
            "new",
            new_epoch - 1,
            new_epoch,
            ThreadId::new("child"),
            "corr",
            (
                ThreadId::new("origin"),
                ThreadId::new(super::super::archive::local("thr", op, "origin")),
            ),
        ),
        attempts: 0,
        next_at_ms: 0,
    }
}

#[test]
fn a_notice_waits_for_its_own_move_to_commit_and_install() {
    assert_eq!(
        due(&entry("op1", 5), &hub(4, "old", None, Some("op1")), "old"),
        Due::Wait
    );
    assert_eq!(
        due(
            &entry("op1", 5),
            &hub(5, "new", Some(("op1", false)), None),
            "old"
        ),
        Due::Wait
    );
    assert_eq!(
        due(
            &entry("op1", 5),
            &hub(5, "new", Some(("op1", true)), None),
            "old"
        ),
        Due::Send
    );
}

#[test]
fn a_cancelled_move_drops_its_notices_and_a_superseded_one_still_sends() {
    assert_eq!(
        due(&entry("op1", 5), &hub(4, "old", None, None), "old"),
        Due::Drop
    );
    assert_eq!(
        due(
            &entry("op1", 5),
            &hub(6, "third", Some(("op2", true)), None),
            "old"
        ),
        Due::Send
    );
}

#[test]
fn the_renamed_origin_is_the_name_the_destination_gives_the_conversation() {
    let e = entry("op1", 5);
    assert_eq!(
        e.notice.new_origin_thread_id.as_str(),
        super::super::archive::local("thr", "op1", "origin")
    );
    assert!(e.notice.new_origin_thread_id.as_str().starts_with("thr_"));
}
