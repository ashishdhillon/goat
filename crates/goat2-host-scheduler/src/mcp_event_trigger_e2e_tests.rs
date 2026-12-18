//! End-to-end tests of the MCP event trigger on a whole `Host` with the fake engine:
//! a bus event -> filter match or mismatch -> the routine fires (or not).

use std::sync::Arc;
use std::time::Duration;

use goat2_contracts::{LogEvent, ThreadId};
use goat2_host_mcp::events::{McpEventBus, McpEventInput, McpEventKind};
use goat2_host_ports::scheduled_tasks::{
    CreateTaskRequest, LastRunStatus, StoredMcpEventFilter, StoredMcpEventKind, StoredSchedule,
    StoredWebhookFilter, StoredWebhookFilterOp, TaskRecord, TaskView,
};
use serde_json::{Value, json};
use tokio::task::JoinHandle;

use super::{McpEventTriggerConfig, start_with};
use crate::core::{Host, HostOptions};
use crate::engine::fake::{FakeEngine, FakeScript};
use crate::runner::Runner;
use crate::stall::StallRecorder;
use crate::store::LaneAStore;

const TEST_TIMEOUT: Duration = Duration::from_secs(10);
const POLL_INTERVAL: Duration = Duration::from_millis(10);

struct Fixture {
    _dir: tempfile::TempDir,
    host: Host,
    bus: Arc<McpEventBus>,
    consumer: JoinHandle<()>,
}

impl Fixture {
    async fn start(min_fire_gap_ms: i64) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let (store, _) = LaneAStore::open(dir.path()).unwrap();
        let host = Host::open(
            HostOptions::new(
                dir.path().to_path_buf(),
                1,
                "test-token".into(),
                dir.path().display().to_string(),
            ),
            Arc::new(store),
            Arc::new(FakeEngine::new(FakeScript::default())),
            StallRecorder::open(dir.path()).unwrap(),
        )
        .unwrap();
        host.set_mcp_url("http://127.0.0.1:1/mcp".into());
        host.start(&[]).await.unwrap();

        let bus = Arc::new(McpEventBus::new());
        let runner = Runner(Arc::clone(host.scheduled_tasks()));
        let consumer = start_with(
            &runner,
            &host,
            Arc::clone(&bus),
            McpEventTriggerConfig {
                min_fire_gap_ms,
                wait_slice: Duration::from_millis(10),
                ..Default::default()
            },
        )
        .expect("running host accepts an MCP event consumer");
        Self {
            _dir: dir,
            host,
            bus,
            consumer,
        }
    }

    fn routine(
        &self,
        title: &str,
        prompt: &str,
        enabled: bool,
        schedule: StoredSchedule,
    ) -> TaskView {
        self.host
            .scheduled_tasks()
            .create_task(CreateTaskRequest {
                project_id: "default".into(),
                title: title.into(),
                prompt: prompt.into(),
                enabled,
                schedule,
                ..Default::default()
            })
            .unwrap()
    }

    fn sentinel(&self, server: &str) -> TaskView {
        self.routine(
            "Sentinel",
            "Prove that all earlier bus events were consumed.",
            true,
            mcp_schedule(server, StoredMcpEventKind::ResourcesUpdated, None),
        )
    }

    fn run_count(&self, id: &str) -> u64 {
        self.host
            .scheduled_tasks()
            .get_task(id)
            .unwrap()
            .unwrap()
            .run_count
    }

    async fn wait_for_succeeded_runs(&self, id: &str, expected: u64) -> TaskRecord {
        tokio::time::timeout(TEST_TIMEOUT, async {
            loop {
                let task = self.host.scheduled_tasks().get_task(id).unwrap().unwrap();
                // `run_count` grows when the firing is admitted; wait for the run to settle and
                // for its watcher to drop the active-run entry (released just after settlement),
                // since the trigger skips a routine whose run is still tracked as active.
                let tracked = self
                    .host
                    .scheduled_tasks()
                    .active_runs()
                    .lock()
                    .unwrap()
                    .values()
                    .any(|run| run.task_id == id);
                if task.run_count >= expected
                    && task.last_run_status != LastRunStatus::Running
                    && !tracked
                {
                    assert_eq!(
                        task.last_run_status,
                        LastRunStatus::Succeeded,
                        "routine run did not succeed"
                    );
                    return task;
                }
                // discipline-allow: test-fixed-sleep bounded poll interval for observable routine state
                tokio::time::sleep(POLL_INTERVAL).await;
            }
        })
        .await
        .unwrap_or_else(|_| {
            let task = self.host.scheduled_tasks().get_task(id).unwrap().unwrap();
            panic!(
                "routine did not reach {expected} settled run(s): run_count={} status={:?} last_run={:?}",
                task.run_count, task.last_run_status, task.last_run
            )
        })
    }

    async fn shutdown(self) {
        self.host.shutdown().await;
        match tokio::time::timeout(TEST_TIMEOUT, self.consumer).await {
            Ok(Ok(())) => {}
            Ok(Err(err)) if err.is_cancelled() => {}
            Ok(Err(err)) => panic!("MCP event consumer panicked: {err}"),
            Err(_) => panic!("MCP event consumer did not end after host shutdown"),
        }
    }
}

fn mcp_schedule(
    server: &str,
    event_kind: StoredMcpEventKind,
    filter: Option<StoredMcpEventFilter>,
) -> StoredSchedule {
    StoredSchedule::McpEvent {
        server: server.into(),
        event_kind,
        filter,
    }
}

fn event(server: &str, kind: McpEventKind) -> McpEventInput {
    McpEventInput {
        server_name: server.into(),
        kind,
        method: Some("notifications/resources/updated".into()),
        uri: Some("file:///watched/main.rs".into()),
        payload: json!({"action": "opened"}),
        at_ms: None,
    }
}

fn accepted_input(host: &Host, task: &TaskRecord) -> (ThreadId, String) {
    let run = task.last_run.as_ref().expect("accepted run");
    let thread = ThreadId::new(run.thread_id.clone().expect("fresh run thread"));
    let text = host
        .store()
        .read_after(&thread, 0)
        .unwrap()
        .into_iter()
        .find_map(|line| match line.event {
            LogEvent::InputAccepted(input) if input.client_request_id == run.firing_id => {
                Some(input.text)
            }
            _ => None,
        })
        .expect("accepted routine input");
    (thread, text)
}

#[tokio::test]
async fn matching_event_fires_routine_with_original_prompt_and_event_json() {
    let fixture = Fixture::start(0).await;
    let routine = fixture.routine(
        "MCP event",
        "Investigate the original prompt.",
        true,
        mcp_schedule("github", StoredMcpEventKind::Notification, None),
    );
    let payload = json!({"action": "opened", "number": 7});
    let mut input = event("github", McpEventKind::Notification);
    input.payload = payload.clone();
    fixture.bus.publish(input);

    let task = fixture
        .wait_for_succeeded_runs(&routine.scheduled_task_id, 1)
        .await;
    assert_eq!(task.run_count, 1);
    let (thread, text) = accepted_input(&fixture.host, &task);
    assert!(fixture.host.store().card(&thread).is_some());
    assert!(text.starts_with("Investigate the original prompt.\n\n<mcp-event-"));
    assert!(text.contains("untrusted data"));
    let event_line = text.lines().rev().nth(1).expect("event JSON line");
    let framed: Value = serde_json::from_str(event_line).unwrap();
    assert_eq!(framed["server"], "github");
    assert_eq!(framed["kind"], "notification");
    assert_eq!(framed["payload"], payload);
    fixture.shutdown().await;
}

#[tokio::test]
async fn server_kind_method_uri_and_payload_mismatches_never_fire() {
    let fixture = Fixture::start(0).await;
    let routine = fixture.routine(
        "Filtered MCP event",
        "Only a complete filter match may fire this.",
        true,
        mcp_schedule(
            "target",
            StoredMcpEventKind::ResourcesUpdated,
            Some(StoredMcpEventFilter {
                method: Some("notifications/resources/updated".into()),
                uri_prefix: Some("file:///watched/".into()),
                payload: Some(vec![StoredWebhookFilter {
                    path: "action".into(),
                    op: StoredWebhookFilterOp::Equals,
                    value: Some(json!("opened")),
                }]),
            }),
        ),
    );
    let sentinel = fixture.sentinel("sentinel-mismatches");

    let wrong_server = event("other", McpEventKind::ResourcesUpdated);
    let wrong_kind = event("target", McpEventKind::ToolsListChanged);
    let mut wrong_method = event("target", McpEventKind::ResourcesUpdated);
    wrong_method.method = Some("notifications/message".into());
    let mut wrong_uri = event("target", McpEventKind::ResourcesUpdated);
    wrong_uri.uri = Some("file:///other/main.rs".into());
    let mut wrong_payload = event("target", McpEventKind::ResourcesUpdated);
    wrong_payload.payload = json!({"action": "closed"});
    for input in [
        wrong_server,
        wrong_kind,
        wrong_method,
        wrong_uri,
        wrong_payload,
    ] {
        fixture.bus.publish(input);
    }
    fixture
        .bus
        .publish(event("sentinel-mismatches", McpEventKind::ResourcesUpdated));

    fixture
        .wait_for_succeeded_runs(&sentinel.scheduled_task_id, 1)
        .await;
    assert_eq!(fixture.run_count(&routine.scheduled_task_id), 0);
    fixture.shutdown().await;
}

#[tokio::test]
async fn disabled_and_non_mcp_event_routines_never_fire() {
    let fixture = Fixture::start(0).await;
    let disabled = fixture.routine(
        "Disabled MCP event",
        "Disabled routines stay quiet.",
        false,
        mcp_schedule("disabled", StoredMcpEventKind::ResourcesUpdated, None),
    );
    let interval = fixture.routine(
        "Interval routine",
        "An interval routine does not consume MCP events.",
        true,
        StoredSchedule::Interval { every_ms: 60_000 },
    );
    let sentinel = fixture.sentinel("sentinel-disabled");
    fixture
        .bus
        .publish(event("disabled", McpEventKind::ResourcesUpdated));
    fixture
        .bus
        .publish(event("sentinel-disabled", McpEventKind::ResourcesUpdated));

    fixture
        .wait_for_succeeded_runs(&sentinel.scheduled_task_id, 1)
        .await;
    assert_eq!(fixture.run_count(&disabled.scheduled_task_id), 0);
    assert_eq!(fixture.run_count(&interval.scheduled_task_id), 0);
    fixture.shutdown().await;
}

#[tokio::test]
async fn identical_event_published_twice_fires_once() {
    let fixture = Fixture::start(0).await;
    let routine = fixture.routine(
        "Deduplicated MCP event",
        "Fire once for one event fingerprint.",
        true,
        mcp_schedule("dedup", StoredMcpEventKind::Notification, None),
    );
    let sentinel = fixture.sentinel("sentinel-dedup");
    let input = event("dedup", McpEventKind::Notification);
    let first = fixture.bus.publish(input.clone());
    fixture
        .wait_for_succeeded_runs(&routine.scheduled_task_id, 1)
        .await;

    let mut duplicate = input;
    duplicate.at_ms = Some(first.at_ms);
    fixture.bus.publish(duplicate);
    fixture
        .bus
        .publish(event("sentinel-dedup", McpEventKind::ResourcesUpdated));
    fixture
        .wait_for_succeeded_runs(&sentinel.scheduled_task_id, 1)
        .await;
    assert_eq!(fixture.run_count(&routine.scheduled_task_id), 1);
    fixture.shutdown().await;
}

#[tokio::test]
async fn cooldown_limits_back_to_back_events_and_zero_gap_allows_a_settled_rerun() {
    let fixture = Fixture::start(60_000).await;
    let routine = fixture.routine(
        "Cooldown MCP event",
        "A large gap drops repeated firings.",
        true,
        mcp_schedule("cooldown", StoredMcpEventKind::Notification, None),
    );
    let sentinel = fixture.sentinel("sentinel-cooldown");
    for number in [1, 2] {
        let mut input = event("cooldown", McpEventKind::Notification);
        input.payload = json!({"number": number});
        fixture.bus.publish(input);
    }
    fixture
        .wait_for_succeeded_runs(&routine.scheduled_task_id, 1)
        .await;
    let mut after_settlement = event("cooldown", McpEventKind::Notification);
    after_settlement.payload = json!({"number": 3});
    fixture.bus.publish(after_settlement);
    fixture
        .bus
        .publish(event("sentinel-cooldown", McpEventKind::ResourcesUpdated));
    fixture
        .wait_for_succeeded_runs(&sentinel.scheduled_task_id, 1)
        .await;
    assert_eq!(fixture.run_count(&routine.scheduled_task_id), 1);
    fixture.shutdown().await;

    let fixture = Fixture::start(0).await;
    let routine = fixture.routine(
        "No cooldown MCP event",
        "A zero gap permits a later firing after settlement.",
        true,
        mcp_schedule("no-cooldown", StoredMcpEventKind::Notification, None),
    );
    for (number, expected_runs) in [(1, 1), (2, 2)] {
        let mut input = event("no-cooldown", McpEventKind::Notification);
        input.payload = json!({"number": number});
        fixture.bus.publish(input);
        fixture
            .wait_for_succeeded_runs(&routine.scheduled_task_id, expected_runs)
            .await;
    }
    assert_eq!(fixture.run_count(&routine.scheduled_task_id), 2);
    fixture.shutdown().await;
}

#[tokio::test]
async fn event_stamped_long_before_trigger_start_never_fires() {
    let fixture = Fixture::start(0).await;
    let routine = fixture.routine(
        "Replay guarded MCP event",
        "Old spool events stay quiet.",
        true,
        mcp_schedule("replay", StoredMcpEventKind::Notification, None),
    );
    let sentinel = fixture.sentinel("sentinel-replay");
    let mut stale = event("replay", McpEventKind::Notification);
    stale.at_ms = Some(0);
    fixture.bus.publish(stale);
    fixture
        .bus
        .publish(event("sentinel-replay", McpEventKind::ResourcesUpdated));

    fixture
        .wait_for_succeeded_runs(&sentinel.scheduled_task_id, 1)
        .await;
    assert_eq!(fixture.run_count(&routine.scheduled_task_id), 0);
    fixture.shutdown().await;
}

#[tokio::test]
async fn consumer_task_ends_after_host_shutdown() {
    let fixture = Fixture::start(0).await;
    fixture.shutdown().await;
}

#[tokio::test]
async fn scheduler_port_start_background_consumes_the_global_bus() {
    use goat2_host_core::scheduled_tasks::SchedulerPort as _;
    let fixture = Fixture::start(0).await;
    // The production wiring: goat2-host installs SchedulerDispatch, whose start_background
    // also starts the consumer on the process-wide goat://mcp/events bus.
    crate::SchedulerDispatch.start_background(fixture.host.scheduled_tasks(), &fixture.host);
    // A fixed name no other test uses (the global bus is shared by the test process). Never a
    // random hex id: the bus redacts digit runs in server names, which made 1 in ~500 ids
    // unmatchable.
    let server = "global-bus-e2e".to_owned();
    let routine = fixture.routine(
        "Global bus MCP event",
        "Fired through the production wiring.",
        true,
        mcp_schedule(&server, StoredMcpEventKind::Notification, None),
    );
    goat2_host_mcp::events::global_mcp_event_bus()
        .publish(event(&server, McpEventKind::Notification));
    fixture
        .wait_for_succeeded_runs(&routine.scheduled_task_id, 1)
        .await;
    fixture.shutdown().await;
}

#[tokio::test]
async fn event_stamped_during_the_last_run_but_read_late_does_not_fire_again() {
    let fixture = Fixture::start(0).await;
    let routine = fixture.routine(
        "Late spool event",
        "Fire once per change, not again for a line read late.",
        true,
        mcp_schedule("late", StoredMcpEventKind::Notification, None),
    );
    let sentinel = fixture.sentinel("sentinel-late");
    let first = fixture
        .bus
        .publish(event("late", McpEventKind::Notification));
    let task = fixture
        .wait_for_succeeded_runs(&routine.scheduled_task_id, 1)
        .await;
    let finished = super::last_firing_finished_ms(&task).expect("settled run has completedAt");
    assert!(finished >= first.at_ms);

    // A line the spool tail reads only now, stamped while the first run was still going.
    let mut late = event("late", McpEventKind::Notification);
    late.payload = json!({"late": true});
    late.at_ms = Some(finished - 1);
    fixture.bus.publish(late);
    fixture
        .bus
        .publish(event("sentinel-late", McpEventKind::ResourcesUpdated));
    fixture
        .wait_for_succeeded_runs(&sentinel.scheduled_task_id, 1)
        .await;
    assert_eq!(fixture.run_count(&routine.scheduled_task_id), 1);

    // A fresh event after the run finished still fires.
    let mut fresh = event("late", McpEventKind::Notification);
    fresh.payload = json!({"fresh": true});
    fixture.bus.publish(fresh);
    fixture
        .wait_for_succeeded_runs(&routine.scheduled_task_id, 2)
        .await;
    fixture.shutdown().await;
}
