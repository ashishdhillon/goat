//! B-17: a team routine step input (`team:<routine>:<firing>:<step>`) sent again after a host
//! restart is answered with the first admission, never admitted twice.

use super::*;
use crate::core::HostOptions;
use crate::engine::fake::{FakeEngine, FakeScript};
use crate::stall::StallRecorder;
use crate::store::{LaneAStore, ThreadStore};
use std::sync::Arc;

fn step_input(key: &str) -> NewInput {
    NewInput {
        caller_run: None,
        from: InputSource::System,
        created_by: None,
        sender_thread_id: None,
        creation_source: None,
        text: "run the step".into(),
        attachments: vec![],
        context_records: vec![],
        mode: Some(InputMode::Followup),
        client_request_id: key.into(),
        kind: None,
        source: None,
        request_hash: None,
        target_boundary: None,
        model_override: None,
    }
}

#[tokio::test]
async fn a_resent_team_step_input_is_admitted_once() {
    let dir = tempfile::tempdir().unwrap();
    let (store, _) = LaneAStore::open(dir.path()).unwrap();
    let store = Arc::new(store);
    let id = ThreadId::new("team-step-target");
    let card: goat2_contracts::ThreadCard = serde_json::from_str(include_str!(
        "../../../../goat2-contracts/tests/fixtures/thread_card/example.json"
    ))
    .unwrap();
    store
        .create(
            &id,
            goat2_contracts::ThreadCreated {
                capability_ceiling: None,
                kind: goat2_contracts::ThreadKind::User,
                title: "team step target".into(),
                project_id: None,
                bot_id: None,
                parent: None,
                launched_by: None,
                side_chat_of: None,
                forked_from: None,
                engine_ref: None,
                workspace: None,
                client_request_id: None,
                request_hash: None,
                engine: card.engine,
                follow_up_mode: FollowUpMode::Followup,
                bot_work_kind: None,
            },
        )
        .unwrap();
    let fake = FakeEngine::new(FakeScript::default());
    let options = HostOptions::new(dir.path().to_path_buf(), 1, "token".into(), "/tmp".into());
    let host = Host::open(
        options,
        store.clone(),
        Arc::new(fake.clone()),
        StallRecorder::open(dir.path()).unwrap(),
    )
    .unwrap();
    host.start(&[]).await.unwrap();
    let actor = host.actor(&id).unwrap();
    let key = format!(
        "{}release:sched-1:build",
        goat2_host_ports::scheduled_tasks::TEAM_STEP_PREFIX
    );
    let mut acks = Vec::new();
    for _ in 0..2 {
        let (reply, received) = oneshot::channel();
        actor.send(Msg::Input(step_input(&key), reply)).unwrap();
        acks.push(received.await.unwrap().unwrap());
    }
    assert_eq!(acks[0].input_id, acks[1].input_id);
    let admitted = store
        .read_after(&id, 0)
        .unwrap()
        .into_iter()
        .filter(
            |line| matches!(&line.event, LogEvent::InputAccepted(i) if i.client_request_id == key),
        )
        .count();
    assert_eq!(admitted, 1, "the step's turn must not be admitted twice");
    host.shutdown().await;
}
