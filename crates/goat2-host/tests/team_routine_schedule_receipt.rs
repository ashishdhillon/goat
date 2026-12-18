//! B-17: a team routine schedule's create keeps a durable receipt. A retry with the same
//! `clientRequestId` after a lost answer or a Host restart replays the first schedule instead of
//! making a second one, and the same key with other arguments is refused.

// Links goat2-host-testkit: its pre-main constructor runs every git of this binary with the test config.
use goat2_host_testkit as _;

use std::sync::Arc;
use std::time::Duration;

use goat2_contracts::{ClientFrame, ScheduledTaskSchedule};
use goat2_host::api::WsHost;
use goat2_host::core::{Host, HostOptions};
use goat2_host::engine::fake::{FakeEngine, FakeScript};
use goat2_host::scheduled_tasks::ScheduleClock;
use goat2_host::stall::StallRecorder;
use goat2_host::store::LaneAStore;
use goat2_host_ports::core::command_receipts::is_reserved_write;

async fn open(path: &std::path::Path) -> Host {
    let clock: ScheduleClock = Arc::new(|| 1_764_616_800_000);
    let opts = HostOptions {
        memory_sample: Duration::from_secs(3600),
        schedule_clock: Some(clock),
        ..HostOptions::new(
            path.to_path_buf(),
            1,
            "ui-token".into(),
            path.display().to_string(),
        )
        .with_scheduler_runner(Arc::new(goat2_host_scheduler::SchedulerDispatch))
    };
    let (store, _) = LaneAStore::open(path).unwrap();
    let host = Host::open(
        opts,
        Arc::new(store),
        Arc::new(FakeEngine::new(FakeScript::default())),
        StallRecorder::open(path).unwrap(),
    )
    .unwrap();
    host.start(&[]).await.unwrap();
    host
}

async fn close(host: Host) {
    host.shutdown().await;
    drop(host);
}

fn create(req_id: &str, key: &str, title: &str, prompt: &str) -> ClientFrame {
    ClientFrame::CreateScheduledTask {
        req_id: req_id.into(),
        client_request_id: key.into(),
        project_id: Some("proj-team".into()),
        title: Some(title.into()),
        prompt: prompt.into(),
        schedule: ScheduledTaskSchedule::Interval {
            every_ms: 3_600_000,
        },
        notification_policy: None,
        enabled: Some(false),
        bound_thread_id: None,
        fresh_session: None,
        gate_script: None,
        gate_timeout_ms: None,
        team_routine_v2_ref: None,
    }
}

async fn count(host: &Host, prompt: &str) -> usize {
    let listed = host
        .command(ClientFrame::ListScheduledTasks {
            req_id: "list".into(),
            client_request_id: format!("list-{}", uuid_like()),
            project_id: None,
        })
        .await
        .unwrap();
    listed
        .scheduled_tasks
        .unwrap()
        .iter()
        .filter(|t| t.prompt == prompt)
        .count()
}

fn uuid_like() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos()
}

#[tokio::test]
async fn a_team_routine_schedule_retry_after_restart_replays_the_first_create() {
    let dir = tempfile::tempdir().unwrap();
    let prompt = "team-routine:release";
    let host = open(dir.path()).await;
    let first = host
        .command(create("r1", "team-create-1", "Release", prompt))
        .await
        .unwrap()
        .scheduled_task
        .expect("created");
    // The answer is lost here: the client only retries after the Host restarted.
    close(host).await;

    let host = open(dir.path()).await;
    let replayed = host
        .command(create("r2", "team-create-1", "Release", prompt))
        .await
        .unwrap()
        .scheduled_task
        .expect("replayed");
    assert_eq!(replayed.scheduled_task_id, first.scheduled_task_id);
    assert_eq!(count(&host, prompt).await, 1);

    let conflict = host
        .command(create("r3", "team-create-1", "Release nightly", prompt))
        .await
        .unwrap_err();
    assert_eq!(conflict.reason, "idempotency_conflict", "{conflict:?}");
    assert_eq!(count(&host, prompt).await, 1);
    // A plain schedule create is checked against the receipt too, so the team key cannot make one.
    let plain = host
        .command(create("r4", "team-create-1", "Check", "Run the check"))
        .await
        .unwrap_err();
    assert_eq!(plain.reason, "idempotency_conflict", "{plain:?}");
    assert_eq!(count(&host, "Run the check").await, 0);
    // A new key for the same routine (a stale view, another device) is refused: one schedule each.
    let second = host
        .command(create("r5", "team-create-2", "Release", prompt))
        .await
        .unwrap_err();
    assert_eq!(second.reason, "invalid_request", "{second:?}");
    assert!(
        second.message.contains("already has a schedule"),
        "{second:?}"
    );
    assert_eq!(count(&host, prompt).await, 1);
    // Ordinary prompts may still be scheduled more than once.
    for key in ["plain-1", "plain-2"] {
        host.command(create(key, key, "Check", "Run the check"))
            .await
            .unwrap();
    }
    assert_eq!(count(&host, "Run the check").await, 2);
    close(host).await;
    // Reserved before it runs, so a Host stopping mid-create answers an unknown outcome to the
    // retry. An ordinary prompt schedule keeps its existing receipt behaviour.
    assert!(is_reserved_write(&create("r", "k", "Release", prompt)));
    assert!(!is_reserved_write(&create(
        "r",
        "k",
        "Check",
        "Run the check"
    )));
}

/// Round 9: the routine's id is read as the scheduler reads it, an unreadable one is refused, and a
/// person's edit cannot point a schedule at a routine that already has one.
#[tokio::test]
async fn inline_routines_are_known_by_their_parsed_id_for_creates_and_edits() {
    let dir = tempfile::tempdir().unwrap();
    let host = open(dir.path()).await;
    let toml = "goat-team-routine/v1\n\"id\" = \"daily\" # quoted key, comment\nname = \"Daily\"";
    let json = "goat-team-routine/v1\n{\"id\":\"daily\",\"name\":\"Daily again\"}";
    host.command(create("t1", "toml-1", "Daily", toml))
        .await
        .unwrap();
    let second = host
        .command(create("t2", "json-1", "Daily", json))
        .await
        .unwrap_err();
    assert_eq!(second.reason, "invalid_request", "{second:?}");
    assert_eq!(count(&host, json).await, 0);

    let unreadable = host
        .command(create(
            "t3",
            "noid-1",
            "No id",
            "goat-team-routine/v1\nname = \"x\"",
        ))
        .await
        .unwrap_err();
    assert_eq!(unreadable.reason, "invalid_request", "{unreadable:?}");

    let plain = host
        .command(create("t4", "plain-1", "Check", "Run the check"))
        .await
        .unwrap()
        .scheduled_task
        .unwrap();
    let edit = |key: &str, prompt: &str| -> ClientFrame {
        serde_json::from_value(serde_json::json!({
            "type": "update_scheduled_task", "reqId": key, "clientRequestId": key,
            "scheduledTaskId": plain.scheduled_task_id, "prompt": prompt,
        }))
        .unwrap()
    };
    let pointed = host.command(edit("e1", json)).await.unwrap_err();
    assert_eq!(pointed.reason, "invalid_request", "{pointed:?}");
    assert_eq!(count(&host, json).await, 0);
    // An edit that keeps the task off team routines is untouched by the rule.
    host.command(edit("e2", "Run the other check"))
        .await
        .unwrap();
    close(host).await;
}
