//! B-08: the confined factory routes every start through the driver's confined launch.

use super::*;
use crate::engine::fake::{FakeEngine, FakeScript};

fn spec() -> SessionSpec {
    let mut spec = SessionSpec::new(
        goat2_contracts::ThreadId::new("thr_api"),
        goat2_contracts::EngineConfig {
            interaction_mode: None,
            provider_instance_id: "codex".into(),
            model_selection: goat2_contracts::ModelSelection {
                instance_id: "codex".into(),
                model: "m".into(),
                options: None,
            },
            runtime_mode: RuntimeMode::FullAccess,
            cwd: "/scratch/thr_api".into(),
        },
        crate::engine::McpEndpoint {
            url: "http://127.0.0.1:1/mcp".into(),
            bearer_token: "token".into(),
        },
    );
    spec.native_subagent_limit = Some(4);
    spec.skills.built_in_skills = vec!["screen-code".into()];
    spec.instructions = Some(Instructions {
        append_system_prompt: Some("owner context".into()),
        first_message_preamble: None,
    });
    spec
}

#[tokio::test]
async fn every_start_is_a_confined_start_with_nothing_to_act_with() {
    let fake = FakeEngine::new(FakeScript::default());
    fake.set_bot_api_confinement(true);
    let confined = ConfinedFactory::new(Arc::new(fake.clone()));
    assert!(!confined.send_gate_support());
    assert!(!confined.screen_approval_identity());
    assert!(confined.prewarm_new_thread(&spec()).is_none());
    let handle = confined.start(spec()).await;
    assert!(handle.is_ok());
    let starts = fake.confined_starts();
    assert_eq!(starts.len(), 1);
    let start = &starts[0];
    assert_eq!(start.runtime_mode, RuntimeMode::ApprovalRequired);
    assert_eq!(start.external_mcp_servers, 0);
    assert!(start.skills_empty);
    assert_eq!(start.native_subagent_limit, Some(0));
    assert_eq!(
        start.instructions.as_deref(),
        Some(BOT_API_CONFINED_INSTRUCTIONS)
    );
    assert_eq!(start.cwd, "/scratch/thr_api");
    // A gated start ignores the gate and is confined as well.
    let _ = confined.start_gated(spec(), None).await;
    assert_eq!(fake.confined_starts().len(), 2);
}

#[tokio::test]
async fn an_engine_without_confinement_refuses_before_starting() {
    let fake = FakeEngine::new(FakeScript::default());
    let confined = ConfinedFactory::new(Arc::new(fake.clone()));
    match confined.start(spec()).await {
        Err(EngineError::NotAllowed(why)) => assert_eq!(why, BOT_API_ENGINE_UNSUPPORTED),
        Err(other) => panic!("{other:?}"),
        Ok(_) => panic!("started"),
    }
    assert!(fake.confined_starts().is_empty());
    assert!(fake.calls().is_empty(), "nothing started");
}

#[test]
fn confine_strips_every_tool_source() {
    let spec = confine(spec());
    assert!(spec.mcp.url.is_empty());
    assert!(spec.mcp.bearer_token.is_empty());
    assert!(spec.external_mcp_servers.is_empty());
    assert!(spec.skills == SessionSkills::default());
}
