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
