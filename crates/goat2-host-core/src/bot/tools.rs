//! A bot's tools (`BotProfile.tools` and `BotProfile.connectors`): host-enforced MCP/connector
//! scoping via the gateway, preserving refusal for narrowed skills or unmediated direct transports.

use std::collections::HashSet;

use goat2_contracts::{BotProfile, BotTools, StoppedBy, ThreadCard, ThreadKind, ThreadStatus};
pub use goat2_host_ports::connectors::scope::{
    BOT_TOOLS_MAX_NAME_CHARS as MAX_NAME_CHARS, BOT_TOOLS_MAX_NAMES as MAX_NAMES,
    BOT_TOOLS_SWITCH_ENV as SWITCH_ENV, bot_tools_stopped_reason as stopped_reason,
    check_bot_tools as check,
};

use crate::core::Host;

/// The bot `card`'s runs belong to: the bot of its own thread, or of the thread that started
/// it on this machine (a local child or a `thread.launch`).
pub(crate) fn owner(host: &Host, card: &ThreadCard) -> Option<BotProfile> {
    if card.kind == ThreadKind::Bot {
        return super::registry::bot_of_thread(host, &card.id);
    }
    let parent = super::routing::parent_thread_id(host, card)?;
    super::registry::bot_of_thread(host, &parent)
}

pub(crate) fn refusal(host: &Host, card: &ThreadCard) -> Option<String> {
    use goat2_host_ports::connectors::scope::BotScopeEvaluator;
    let b = owner(host, card)?;
    let mcp = &host.inner.mcp;
    let bad = mcp.connectors().map(|s| s.registry.has_corrupt_manifests());
    // B-14: narrowed skills run on a driver that keeps the others off (it refuses itself when
    // it cannot); every other driver still refuses them here.
    let id = card.engine.provider_instance_id.as_str();
    let skills_enforced = (host.inner.providers.factory_for_start(id))
        .is_ok_and(|(factory, ..)| factory.enforces_skill_scope());
    if !BotScopeEvaluator::needs_tool_refusal(
        b.tools.as_ref(),
        b.connectors.as_ref(),
        mcp.oauth().is_some(),
        bad,
        skills_enforced,
    ) {
        return None;
    }
    let dst = host
        .inner
        .providers
        .instance(id)
        .and_then(|i| i.display_name.clone())
        .unwrap_or_else(|| id.to_owned());
    Some(format!(
        "{}'s tool limits can't be applied on {dst}.",
        b.name
    ))
}

/// The skills a session of `card` may load: its bot's `tools.skills` (B-14); all when it has no
/// bot or no limits.
pub(crate) fn skill_scope(host: &Host, card: &ThreadCard) -> crate::engine::SkillScope {
    use crate::engine::SkillScope;
    use goat2_contracts::BotToolAllowlist;
    let tools = owner(host, card).and_then(|b| b.tools);
    match tools.map(|t| t.skills) {
        None | Some(BotToolAllowlist::All(_)) => SkillScope::All,
        Some(BotToolAllowlist::Only(names)) => SkillScope::Only(names.into_iter().collect()),
        Some(BotToolAllowlist::Except(deny)) => {
            SkillScope::Except(deny.except.into_iter().collect())
        }
    }
}

/// Keeps out of `skills` the built-in skills its scope does not allow, so GOAT never hands the
/// engine a skill its bot may not load.
pub(crate) fn narrow_session_skills(skills: &mut crate::engine::SessionSkills) {
    let scope = skills.skill_scope.clone();
    skills.built_in_skills.retain(|name| scope.allows(name));
    for (name, path) in [
        ("screen-code", &mut skills.screen_code_skill_path),
        ("browser", &mut skills.browser_skill_path),
        ("computer-use", &mut skills.computer_use_skill_path),
        ("phone-use", &mut skills.phone_use_skill_path),
        ("code-mode", &mut skills.code_mode_skill_path),
        ("artifacts", &mut skills.artifacts_skill_path),
    ] {
        if !scope.allows(name) {
            *path = None;
        }
    }
}

/// The stop reason for work launched from `thread` when that thread's bot has narrowed tools
/// (a remote launch that answered after the narrowing, S1b).
pub(crate) fn narrowed_reason(host: &Host, thread: &goat2_contracts::ThreadId) -> Option<String> {
    let card = host.inner.store.card(thread)?;
    let bot = owner(host, &card)?;
    BotTools::narrowed(None, bot.tools.as_ref()).then(|| stopped_reason(&bot))
}

/// v1 `stopForBotToolsChange`: cancel local and queued remote work of `bot` with `ToolsChanged`.
pub async fn stop_running(host: &Host, bot: &BotProfile) -> Vec<goat2_contracts::ThreadId> {
    let reason = stopped_reason(bot);
    let owned: Vec<ThreadCard> = host
        .inner
        .store
        .cards()
        .into_iter()
        .filter(|c| owner(host, c).is_some_and(|b| b.bot_id == bot.bot_id))
        .collect();
    let mut stopped = Vec::new();
    for card in &owned {
        let busy = card.active_run_id.is_some()
            || matches!(
                card.status,
                ThreadStatus::Queued | ThreadStatus::Running | ThreadStatus::NeedsYou
            );
        if !busy {
            continue;
        }
        let reason = Some(reason.clone());
        // Never queued behind a start in flight (Host::cancel_task).
        let cancelled = host
            .cancel_task(&card.id, reason, Some(StoppedBy::ToolsChanged))
            .await;
        match cancelled {
            Ok(outcome) if outcome.cancelled => stopped.push(card.id.clone()),
            Ok(_) => {}
            Err(refusal) => {
                tracing::warn!(thread = %card.id, bot = %bot.bot_id, reason = %refusal.message, "could not stop a thread after the bot's tools changed");
            }
        }
    }
    let origins: HashSet<goat2_contracts::ThreadId> = owned.into_iter().map(|c| c.id).collect();
    enqueue_remote_cancels(host, &origins, &reason, StoppedBy::ToolsChanged);
    stopped
}

/// B-14: stops the idle engine sessions of `bot`'s threads (its own, its workers and launches) so
/// their next run starts under the bot's current skill limits. A busy one is left to
/// [stop_running] or keeps the limits it started with until its run ends.
pub async fn retire_idle_sessions(host: &Host, bot: &BotProfile) {
    let owned: Vec<ThreadCard> = (host.inner.store.cards().into_iter())
        .filter(|c| owner(host, c).is_some_and(|b| b.bot_id == bot.bot_id))
        .collect();
    for card in owned {
        if host.runtime_of(&card.id).is_some_and(|rt| rt.session_alive) {
            let _ = host.stop_idle_session_for_workspace(&card.id).await;
        }
    }
}

/// Retire active and idle provider sessions when the owning bot's capabilities narrow.
pub async fn stop_for_capabilities(host: &Host, bot: &BotProfile) -> Result<(), String> {
    let reason = format!("Stopped: {}'s capabilities changed", bot.name);
    let mut owned: Vec<(usize, ThreadCard)> = host
        .inner
        .store
        .cards()
        .into_iter()
        .filter_map(|card| {
            goat2_host_ports::connectors::scope::bot_capability_depth(&card, bot, |id| {
                host.inner.store.card(id)
            })
            .map(|depth| (depth, card))
        })
        .collect();
    // Children first: a parent's normal cancellation cascade must not obscure their
    // capability-specific stop reason.
    owned.sort_by_key(|(depth, _)| std::cmp::Reverse(*depth));
    let mut failed = false;
    for (_, card) in &owned {
        let live = host
            .runtime_of(&card.id)
            .is_some_and(|runtime| runtime.session_alive || runtime.active_run.is_some())
            || matches!(
                card.status,
                ThreadStatus::Queued | ThreadStatus::Running | ThreadStatus::NeedsYou
            );
        if !live {
            continue;
        }
        // Never queued behind a start in flight (Host::stop_for_capability_change).
        if let Err(refusal) = host
            .stop_for_capability_change(&card.id, reason.clone())
            .await
        {
            failed = true;
            tracing::warn!(thread = %card.id, bot = %bot.bot_id, reason = %refusal.message, "could not stop a thread after capabilities narrowed");
        }
    }
    let origins: HashSet<_> = owned.into_iter().map(|(_, card)| card.id).collect();
    enqueue_remote_cancels(host, &origins, &reason, StoppedBy::CapabilitiesChanged);
    if failed {
        Err("capabilities were saved but at least one session could not be stopped".into())
    } else {
        Ok(())
    }
}

fn enqueue_remote_cancels(
    host: &Host,
    origins: &HashSet<goat2_contracts::ThreadId>,
    reason: &str,
    stopped_by: StoppedBy,
) {
    let (queued, _) =
        host.inner
            .mesh
            .remote_dispatch()
            .queue_cancels_from(origins, reason, Some(stopped_by));
    if queued > 0 {
        let host = host.clone();
        tokio::spawn(async move {
            crate::mcp::remote_dispatch::run_pending_cancels(
                &host,
                chrono::Utc::now().timestamp_millis(),
                true,
            )
            .await;
        });
    }
}

/// Try every queued remote cancel of narrowed bots now, whatever its backoff (tests, and a
/// person's retry); a failure still backs off from now.
pub async fn retry_remote_cancels(host: &Host) {
    crate::mcp::remote_dispatch::run_pending_cancels(
        host,
        chrono::Utc::now().timestamp_millis(),
        true,
    )
    .await;
}

/// Tests only: the host's remote dispatch service (legacy-peer and lost-answer hooks).
#[doc(hidden)]
pub fn remote_dispatch_for_tests(
    host: &Host,
) -> std::sync::Arc<crate::mcp::remote_dispatch::RemoteDispatchService> {
    host.inner.mesh.remote_dispatch().clone()
}

/// How many remote cancels still wait to reach their machine.
pub fn pending_remote_cancels(host: &Host) -> usize {
    host.inner.mesh.remote_dispatch().pending_cancels().len()
}
