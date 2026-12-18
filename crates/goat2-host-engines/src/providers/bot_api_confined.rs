//! B-08: the factory a fenced thread's engine starts with. A thread fenced with
//! [goat2_contracts::bot_api::ExecutionFence::BotApiConfined] (an external bot API turn without the owner grant) starts only
//! through [EngineFactory::start_bot_api_confined], with no MCP servers, no skills, no native
//! subagents, approval-required and only the confined instructions; an engine that cannot run
//! without tools refuses before anything starts. It never takes a warmed process and never
//! offers the memory send gate (a confined session carries no memory).

use std::sync::Arc;

use async_trait::async_trait;
use goat2_contracts::RuntimeMode;
use goat2_contracts::bot_api::{BOT_API_CONFINED_INSTRUCTIONS, BOT_API_ENGINE_UNSUPPORTED};

use crate::engine::{
    EngineError, EngineFactory, EngineHandle, Instructions, ProviderTarget, SessionSkills,
    SessionSpec,
};

impl super::Providers {
    /// [Self::factory_for_start] for the thread `card`: a confined thread gets [ConfinedFactory]
    /// around its driver.
    pub fn start_factory(
        &self,
        instance_id: &str,
        card: Option<goat2_contracts::ThreadCard>,
    ) -> Result<(Arc<dyn EngineFactory>, ProviderTarget, String), String> {
        let (factory, target, driver) = self.factory_for_start(instance_id)?;
        if card.is_some_and(|card| card.execution_fence.is_confined()) {
            return Ok((Arc::new(ConfinedFactory::new(factory)), target, driver));
        }
        Ok((factory, target, driver))
    }
}

/// Starts every session of its thread as a bot API confined session.
pub struct ConfinedFactory {
    inner: Arc<dyn EngineFactory>,
}

impl ConfinedFactory {
    pub fn new(inner: Arc<dyn EngineFactory>) -> Self {
        Self { inner }
    }
}

/// What a confined session may carry: the host's spec with every tool source removed.
pub fn confine(mut spec: SessionSpec) -> SessionSpec {
    spec.external_mcp_servers.clear();
    spec.mcp.url.clear();
    spec.mcp.bearer_token.clear();
    spec.skills = SessionSkills::default();
    spec.native_subagent_limit = Some(0);
    spec.engine.runtime_mode = RuntimeMode::ApprovalRequired;
    spec.instructions = Some(Instructions {
        append_system_prompt: Some(BOT_API_CONFINED_INSTRUCTIONS.to_owned()),
        first_message_preamble: None,
    });
    spec
}

#[async_trait]
impl EngineFactory for ConfinedFactory {
    async fn start(&self, spec: SessionSpec) -> Result<EngineHandle, EngineError> {
        if !self.inner.supports_bot_api_confinement() {
            return Err(EngineError::NotAllowed(
                BOT_API_ENGINE_UNSUPPORTED.to_owned(),
            ));
        }
        self.inner.start_bot_api_confined(confine(spec)).await
    }

    fn capabilities(&self) -> goat2_contracts::ProviderCapabilities {
        self.inner.capabilities()
    }

    fn supports_bot_api_confinement(&self) -> bool {
        self.inner.supports_bot_api_confinement()
    }

    async fn start_bot_api_confined(&self, spec: SessionSpec) -> Result<EngineHandle, EngineError> {
        self.start(spec).await
    }
}

#[cfg(test)]
#[path = "bot_api_confined_tests.rs"]
mod tests;
