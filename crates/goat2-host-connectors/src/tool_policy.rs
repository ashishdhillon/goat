//! Per-tool approval tiers and per-bot read-only allows.
//!
//! Tiers only add friction on top of D5. AlwaysAllow is stored only for a host-verified read-only
//! name whose classification is None, and that check runs again at call time.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use goat2_contracts::{
    ApprovalDecisionScope, BotReadOnlyAllowRecord, ExternalActionClass, ToolApprovalTier,
    ToolApprovalTierRecord,
};
use serde::{Deserialize, Serialize};

use crate::auto_review::AutoReviewOutcome;
use crate::policy::{D5Peek, ExternalSendClassification, ExternalSendLabeler};
use crate::provenance::TurnProvenance;

/// Errors from the tier and bot-allow stores.
#[derive(Debug, thiserror::Error)]
pub enum ToolPolicyError {
    #[error("invalid field: {0}")]
    InvalidField(&'static str),
    #[error("wildcards are forbidden")]
    WildcardForbidden,
    #[error("always allow is only for a host-verified read-only tool")]
    AlwaysAllowReadOnly,
    #[error("default write tier must be needs_approval, auto_review, or cleared")]
    InvalidDefaultWriteTier,
    #[error("io error: {0}")]
    Io(String),
}

impl ToolPolicyError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidField(_) => "invalid_field",
            Self::WildcardForbidden => "wildcard_forbidden",
            Self::AlwaysAllowReadOnly => "always_allow_read_only",
            Self::InvalidDefaultWriteTier => "invalid_default_write_tier",
            Self::Io(_) => "persist_failed",
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedToolTiers {
    tiers: Vec<ToolApprovalTierRecord>,
    #[serde(default)]
    default_write_tier: Option<ToolApprovalTier>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedBotAllows {
    allows: Vec<BotReadOnlyAllowRecord>,
}

/// Persisted connector-tool-tiers.json under the host data directory.
pub struct ToolTierStore {
    path: PathBuf,
    state: Mutex<PersistedToolTiers>,
}

impl ToolTierStore {
    pub fn open(data_dir: &Path) -> Result<Self, ToolPolicyError> {
        let path = data_dir.join("connector-tool-tiers.json");
        let state = read_json(&path)?;
        Ok(Self {
            path,
            state: Mutex::new(state),
        })
    }

    pub fn tier_for(&self, connector_id: &str, tool_name: &str) -> Option<ToolApprovalTier> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .tiers
            .iter()
            .find(|t| t.connector_id == connector_id && t.tool_name == tool_name)
            .map(|t| t.tier)
    }

    pub fn default_write_tier(&self) -> Option<ToolApprovalTier> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.default_write_tier
    }

    pub fn list_tiers(&self) -> Vec<ToolApprovalTierRecord> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut tiers = guard.tiers.clone();
        tiers.sort_by(|a, b| (&a.connector_id, &a.tool_name).cmp(&(&b.connector_id, &b.tool_name)));
        tiers
    }

    pub fn blocked_tool_names(&self, connector_id: &str) -> Vec<String> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut names: Vec<String> = guard
            .tiers
            .iter()
            .filter(|t| t.connector_id == connector_id && t.tier == ToolApprovalTier::Blocked)
            .map(|t| t.tool_name.clone())
            .collect();
        names.sort();
        names
    }

    /// Sets or clears the exact (connector_id, tool_name) tier. None clears it.
    /// AlwaysAllow is accepted only for a host-verified read-only name that classifies as None.
    pub fn set_tier(
        &self,
        connector_id: &str,
        tool_name: &str,
        tier: Option<ToolApprovalTier>,
        upstream_url: Option<&str>,
        catalog_preset_id: Option<&str>,
        now_ms: i64,
    ) -> Result<(), ToolPolicyError> {
        let connector_id = reject_token(connector_id, "connector_id")?;
        let tool_name = reject_token(tool_name, "tool_name")?;
        if tier == Some(ToolApprovalTier::AlwaysAllow)
            && !always_allow_name_ok(connector_id, upstream_url, catalog_preset_id, tool_name)
        {
            return Err(ToolPolicyError::AlwaysAllowReadOnly);
        }
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut next = guard.clone();
        next.tiers
            .retain(|t| !(t.connector_id == connector_id && t.tool_name == tool_name));
        if let Some(tier) = tier {
            next.tiers.push(ToolApprovalTierRecord {
                connector_id: connector_id.to_owned(),
                tool_name: tool_name.to_owned(),
                tier,
                updated_at_ms: now_ms,
            });
        }
        // Persist first; memory changes only after the file holds the new state.
        atomic_write(&self.path, &next)?;
        *guard = next;
        Ok(())
    }

    /// Accepts only NeedsApproval, AutoReview, or None (clear).
    pub fn set_default_write_tier(
        &self,
        tier: Option<ToolApprovalTier>,
    ) -> Result<(), ToolPolicyError> {
        if matches!(
            tier,
            Some(ToolApprovalTier::AlwaysAllow | ToolApprovalTier::Blocked)
        ) {
            return Err(ToolPolicyError::InvalidDefaultWriteTier);
        }
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut next = guard.clone();
        next.default_write_tier = tier;
        atomic_write(&self.path, &next)?;
        *guard = next;
        Ok(())
    }
}

/// Persisted connector-bot-readonly-allows.json under the host data directory.
pub struct BotReadOnlyAllowStore {
    path: PathBuf,
    state: Mutex<PersistedBotAllows>,
}

impl BotReadOnlyAllowStore {
    pub fn open(data_dir: &Path) -> Result<Self, ToolPolicyError> {
        let path = data_dir.join("connector-bot-readonly-allows.json");
        let state = read_json(&path)?;
        Ok(Self {
            path,
            state: Mutex::new(state),
        })
    }

    pub fn list(&self) -> Vec<BotReadOnlyAllowRecord> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut allows = guard.allows.clone();
        allows.sort_by(|a, b| {
            (&a.bot_id, &a.connector_id, &a.account_id, &a.tool_name).cmp(&(
                &b.bot_id,
                &b.connector_id,
                &b.account_id,
                &b.tool_name,
            ))
        });
        allows
    }

    pub fn matches(
        &self,
        bot_id: &str,
        connector_id: &str,
        account_id: &str,
        tool_name: &str,
    ) -> bool {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.allows.iter().any(|a| {
            a.bot_id == bot_id
                && a.connector_id == connector_id
                && a.account_id == account_id
                && a.tool_name == tool_name
        })
    }

    pub fn add(
        &self,
        record: BotReadOnlyAllowRecord,
        upstream_url: Option<&str>,
        catalog_preset_id: Option<&str>,
    ) -> Result<(), ToolPolicyError> {
        let bot_id = reject_token(&record.bot_id, "bot_id")?;
        let connector_id = reject_token(&record.connector_id, "connector_id")?;
        let account_id = reject_token(&record.account_id, "account_id")?;
        let tool_name = reject_token(&record.tool_name, "tool_name")?;
        if !always_allow_name_ok(connector_id, upstream_url, catalog_preset_id, tool_name) {
            return Err(ToolPolicyError::AlwaysAllowReadOnly);
        }
        let stored = BotReadOnlyAllowRecord {
            bot_id: bot_id.to_owned(),
            connector_id: connector_id.to_owned(),
            account_id: account_id.to_owned(),
            tool_name: tool_name.to_owned(),
        };
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !guard.allows.iter().any(|a| a == &stored) {
            let mut next = guard.clone();
            next.allows.push(stored);
            atomic_write(&self.path, &next)?;
            *guard = next;
        }
        Ok(())
    }

    pub fn revoke(&self, record: &BotReadOnlyAllowRecord) -> Result<bool, ToolPolicyError> {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut next = guard.clone();
        next.allows.retain(|a| a != record);
        let removed = next.allows.len() != guard.allows.len();
        if removed {
            atomic_write(&self.path, &next)?;
            *guard = next;
        }
        Ok(removed)
    }
}

fn reject_token<'a>(value: &'a str, field: &'static str) -> Result<&'a str, ToolPolicyError> {
    let value = value.trim();
    if value.is_empty() {
        return Err(ToolPolicyError::InvalidField(field));
    }
    if value.contains('*') || value.contains('?') {
        return Err(ToolPolicyError::WildcardForbidden);
    }
    Ok(value)
}

pub fn always_allow_name_ok(
    connector_id: &str,
    upstream_url: Option<&str>,
    catalog_preset_id: Option<&str>,
    tool_name: &str,
) -> bool {
    ExternalSendLabeler::is_host_verified_readonly_name(tool_name)
        && !ExternalSendLabeler::is_non_replayable_write_name(tool_name)
        && ExternalSendLabeler::classify_with_context(
            connector_id,
            upstream_url,
            catalog_preset_id,
            tool_name,
        ) == ExternalSendClassification::None
}

pub fn host_action_class(
    connector_id: &str,
    upstream_url: Option<&str>,
    catalog_preset_id: Option<&str>,
    tool_name: &str,
) -> ExternalActionClass {
    match ExternalSendLabeler::classify_with_context(
        connector_id,
        upstream_url,
        catalog_preset_id,
        tool_name,
    ) {
        ExternalSendClassification::PermanentEmailDeletion
        | ExternalSendClassification::HighRiskOneShot => ExternalActionClass::HighRiskOneShot,
        ExternalSendClassification::GmailDraftToSend
        | ExternalSendClassification::ExternalMessageOrInvite => ExternalActionClass::ExternalSend,
        ExternalSendClassification::None
            if ExternalSendLabeler::is_host_verified_readonly_name(tool_name) =>
        {
            ExternalActionClass::ReadOnly
        }
        ExternalSendClassification::None => ExternalActionClass::Write,
    }
}

/// Scopes offered on an external-action card. Once is always present.
pub fn approval_allowed_scopes(
    bot_id: Option<&str>,
    connector_id: &str,
    upstream_url: Option<&str>,
    catalog_preset_id: Option<&str>,
    tool_name: &str,
    class: ExternalSendClassification,
    recipient_or_target: Option<&str>,
) -> Vec<ApprovalDecisionScope> {
    let mut scopes = vec![ApprovalDecisionScope::Once];
    if bot_id.is_some()
        && always_allow_name_ok(connector_id, upstream_url, catalog_preset_id, tool_name)
        && class == ExternalSendClassification::None
    {
        scopes.push(ApprovalDecisionScope::AlwaysForThisBotReadOnly);
    }
    if class == ExternalSendClassification::ExternalMessageOrInvite
        && recipient_or_target.is_some_and(|t| !t.trim().is_empty())
        && !recipient_or_target.is_some_and(|t| t.contains('*') || t.contains('?'))
    {
        scopes.push(ApprovalDecisionScope::StandingGrantExact);
    }
    scopes
}

/// Decision for one tools/call item. D5 is a non-consuming peek. Tiers never relax it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ToolCallDecision {
    Allow,
    /// Allowed because a matching single-use receipt is present. Consume it at dispatch.
    AllowWithReceipt,
    DraftToSend,
    HardBlock {
        code: &'static str,
        message: String,
    },
    Deny {
        code: &'static str,
        message: String,
    },
    NeedsApproval {
        reason: &'static str,
    },
}

pub struct ToolCallContext<'a> {
    pub connector_id: &'a str,
    pub upstream_url: Option<&'a str>,
    pub catalog_preset_id: Option<&'a str>,
    pub account_id: &'a str,
    pub bot_id: Option<&'a str>,
    pub tool_name: &'a str,
    pub peek: &'a D5Peek,
    pub matching_receipt: bool,
    pub tiers: &'a ToolTierStore,
    pub allows: &'a BotReadOnlyAllowStore,
    pub provenance: &'a TurnProvenance,
    pub auto_review: Option<&'a AutoReviewOutcome>,
}

/// Precedence: an explicit Blocked wins for everyone; then a bot's own read-only allow (the
/// person's narrower choice for that bot, made on a card); then the tool's tier; then, for a write,
/// the default write tier.
pub fn effective_approval_tier(ctx: &ToolCallContext<'_>) -> Option<ToolApprovalTier> {
    let explicit = ctx.tiers.tier_for(ctx.connector_id, ctx.tool_name);
    if explicit == Some(ToolApprovalTier::Blocked) {
        return explicit;
    }
    if let Some(bot_id) = ctx.bot_id
        && ctx
            .allows
            .matches(bot_id, ctx.connector_id, ctx.account_id, ctx.tool_name)
        && always_allow_name_ok(
            ctx.connector_id,
            ctx.upstream_url,
            ctx.catalog_preset_id,
            ctx.tool_name,
        )
    {
        return Some(ToolApprovalTier::AlwaysAllow);
    }
    explicit.or_else(|| inherited_default(ctx.tiers, ctx.tool_name))
}

/// The tier a tool has without any bot allow: its own, else the default write tier for a write.
pub fn inherited_tier(
    tiers: &ToolTierStore,
    connector_id: &str,
    tool_name: &str,
) -> Option<ToolApprovalTier> {
    tiers
        .tier_for(connector_id, tool_name)
        .or_else(|| inherited_default(tiers, tool_name))
}

fn inherited_default(tiers: &ToolTierStore, tool_name: &str) -> Option<ToolApprovalTier> {
    if ExternalSendLabeler::is_host_verified_readonly_name(tool_name) {
        None
    } else {
        tiers.default_write_tier()
    }
}

pub fn evaluate_tool_call(ctx: &ToolCallContext<'_>) -> ToolCallDecision {
    if let D5Peek::HardBlock { code, message } = ctx.peek {
        return ToolCallDecision::HardBlock {
            code,
            message: message.clone(),
        };
    }
    let tier = effective_approval_tier(ctx);
    if tier == Some(ToolApprovalTier::Blocked) {
        return ToolCallDecision::Deny {
            code: "tool_blocked_by_policy",
            message: format!(
                "Tool '{}' on '{}' is blocked by policy.",
                ctx.tool_name, ctx.connector_id
            ),
        };
    }
    if matches!(ctx.peek, D5Peek::DraftToSend) {
        return ToolCallDecision::DraftToSend;
    }
    if let D5Peek::HumanReceiptRequired {
        has_valid_receipt, ..
    } = ctx.peek
    {
        return decide_high_risk(ctx, tier, *has_valid_receipt || ctx.matching_receipt);
    }
    if let D5Peek::ConsentRequired {
        standing_grant_matches,
        has_valid_receipt,
    } = ctx.peek
    {
        return decide_external_send(
            ctx,
            tier,
            *standing_grant_matches,
            *has_valid_receipt || ctx.matching_receipt,
        );
    }
    decide_unconstrained(ctx, tier)
}

fn decide_high_risk(
    ctx: &ToolCallContext<'_>,
    tier: Option<ToolApprovalTier>,
    has_receipt: bool,
) -> ToolCallDecision {
    if tier == Some(ToolApprovalTier::AutoReview) {
        match reviewed(ctx) {
            AutoReviewOutcome::Block { .. } => return blocked_by_review(),
            AutoReviewOutcome::Allow | AutoReviewOutcome::Escalate { .. } => {}
        }
    }
    if has_receipt {
        ToolCallDecision::AllowWithReceipt
    } else {
        ToolCallDecision::NeedsApproval {
            reason: "high_risk_one_shot",
        }
    }
}

fn decide_external_send(
    ctx: &ToolCallContext<'_>,
    tier: Option<ToolApprovalTier>,
    standing_grant_matches: bool,
    has_receipt: bool,
) -> ToolCallDecision {
    let d5_ok = standing_grant_matches || has_receipt;
    match tier {
        Some(ToolApprovalTier::AutoReview) => match reviewed(ctx) {
            // A block is final, even over a person's receipt.
            AutoReviewOutcome::Block { .. } => blocked_by_review(),
            // A person approved exactly this call: an escalation (untrusted run, no classifier)
            // never holds it again.
            AutoReviewOutcome::Allow | AutoReviewOutcome::Escalate { .. } if has_receipt => {
                ToolCallDecision::AllowWithReceipt
            }
            AutoReviewOutcome::Allow if d5_ok => ToolCallDecision::Allow,
            AutoReviewOutcome::Allow | AutoReviewOutcome::Escalate { .. } => {
                ToolCallDecision::NeedsApproval {
                    reason: if d5_ok {
                        "auto_review_escalated"
                    } else {
                        "external_send"
                    },
                }
            }
        },
        Some(ToolApprovalTier::NeedsApproval | ToolApprovalTier::AlwaysAllow) => {
            if has_receipt {
                ToolCallDecision::AllowWithReceipt
            } else {
                ToolCallDecision::NeedsApproval {
                    reason: "needs_approval",
                }
            }
        }
        Some(ToolApprovalTier::Blocked) | None => {
            if has_receipt {
                ToolCallDecision::AllowWithReceipt
            } else if standing_grant_matches {
                ToolCallDecision::Allow
            } else {
                ToolCallDecision::NeedsApproval {
                    reason: "external_send",
                }
            }
        }
    }
}

fn decide_unconstrained(
    ctx: &ToolCallContext<'_>,
    tier: Option<ToolApprovalTier>,
) -> ToolCallDecision {
    match tier {
        Some(ToolApprovalTier::AlwaysAllow) => {
            if always_allow_name_ok(
                ctx.connector_id,
                ctx.upstream_url,
                ctx.catalog_preset_id,
                ctx.tool_name,
            ) {
                ToolCallDecision::Allow
            } else if ctx.matching_receipt {
                ToolCallDecision::AllowWithReceipt
            } else {
                ToolCallDecision::NeedsApproval {
                    reason: "needs_approval",
                }
            }
        }
        Some(ToolApprovalTier::AutoReview) => match reviewed(ctx) {
            AutoReviewOutcome::Allow => ToolCallDecision::Allow,
            AutoReviewOutcome::Block { .. } => blocked_by_review(),
            AutoReviewOutcome::Escalate { .. } => {
                if ctx.matching_receipt {
                    ToolCallDecision::AllowWithReceipt
                } else {
                    ToolCallDecision::NeedsApproval {
                        reason: "auto_review_escalated",
                    }
                }
            }
        },
        Some(ToolApprovalTier::NeedsApproval) => {
            if ctx.matching_receipt {
                ToolCallDecision::AllowWithReceipt
            } else {
                ToolCallDecision::NeedsApproval {
                    reason: "needs_approval",
                }
            }
        }
        Some(ToolApprovalTier::Blocked) | None => ToolCallDecision::Allow,
    }
}

fn reviewed(ctx: &ToolCallContext<'_>) -> AutoReviewOutcome {
    ctx.auto_review
        .cloned()
        .unwrap_or(AutoReviewOutcome::Escalate {
            reason: "no_classifier".to_owned(),
        })
}

fn blocked_by_review() -> ToolCallDecision {
    ToolCallDecision::Deny {
        code: "auto_review_blocked",
        message: "Auto review blocked this tool call.".to_owned(),
    }
}

fn read_json<T: serde::de::DeserializeOwned + Default>(path: &Path) -> Result<T, ToolPolicyError> {
    match fs::read(path) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes).unwrap_or_default()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(T::default()),
        Err(e) => Err(ToolPolicyError::Io(e.to_string())),
    }
}

fn atomic_write<T: Serialize>(path: &Path, state: &T) -> Result<(), ToolPolicyError> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| ToolPolicyError::Io(e.to_string()))?;
    }
    let tmp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    let bytes = serde_json::to_vec_pretty(state).map_err(|e| ToolPolicyError::Io(e.to_string()))?;
    fs::write(&tmp, &bytes).map_err(|e| ToolPolicyError::Io(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        ToolPolicyError::Io(e.to_string())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::StandingGrantStore;
    use serde_json::json;

    fn stores() -> (
        tempfile::TempDir,
        ToolTierStore,
        BotReadOnlyAllowStore,
        StandingGrantStore,
    ) {
        let dir = tempfile::tempdir().unwrap();
        let tiers = ToolTierStore::open(dir.path()).unwrap();
        let allows = BotReadOnlyAllowStore::open(dir.path()).unwrap();
        let grants = StandingGrantStore::open(dir.path()).unwrap();
        (dir, tiers, allows, grants)
    }

    #[allow(clippy::too_many_arguments)] // -- test builder: one argument per context field a case varies
    fn ctx<'a>(
        tiers: &'a ToolTierStore,
        allows: &'a BotReadOnlyAllowStore,
        peek: &'a D5Peek,
        tool: &'a str,
        bot: Option<&'a str>,
        receipt: bool,
        review: Option<&'a AutoReviewOutcome>,
        provenance: &'a TurnProvenance,
    ) -> ToolCallContext<'a> {
        ToolCallContext {
            connector_id: "slack",
            upstream_url: Some("https://slack.example/mcp"),
            catalog_preset_id: Some("slack"),
            account_id: "work",
            bot_id: bot,
            tool_name: tool,
            peek,
            matching_receipt: receipt,
            tiers,
            allows,
            provenance,
            auto_review: review,
        }
    }

    #[test]
    fn always_allow_rejects_writes_wildcards_and_bad_default_tier() {
        let (_dir, tiers, allows, _grants) = stores();
        let err = tiers
            .set_tier(
                "slack",
                "create_page",
                Some(ToolApprovalTier::AlwaysAllow),
                None,
                None,
                1,
            )
            .unwrap_err();
        assert_eq!(err.code(), "always_allow_read_only");
        let err = tiers
            .set_tier(
                "slack",
                "list_*",
                Some(ToolApprovalTier::NeedsApproval),
                None,
                None,
                1,
            )
            .unwrap_err();
        assert_eq!(err.code(), "wildcard_forbidden");
        tiers
            .set_tier(
                "slack",
                "list_pages",
                Some(ToolApprovalTier::AlwaysAllow),
                None,
                Some("slack"),
                1,
            )
            .unwrap();
        assert_eq!(
            tiers.tier_for("slack", "list_pages"),
            Some(ToolApprovalTier::AlwaysAllow)
        );
        let err = tiers
            .set_default_write_tier(Some(ToolApprovalTier::AlwaysAllow))
            .unwrap_err();
        assert_eq!(err.code(), "invalid_default_write_tier");
        tiers
            .set_default_write_tier(Some(ToolApprovalTier::NeedsApproval))
            .unwrap();
        tiers.set_default_write_tier(None).unwrap();
        let err = allows
            .add(
                BotReadOnlyAllowRecord {
                    bot_id: "bot".into(),
                    connector_id: "slack".into(),
                    account_id: "work".into(),
                    tool_name: "create_page".into(),
                },
                None,
                None,
            )
            .unwrap_err();
        assert_eq!(err.code(), "always_allow_read_only");
    }

    #[test]
    fn evaluate_respects_d5_before_tiers() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("connector-tool-tiers.json"),
            json!({
                "tiers": [{
                    "connectorId": "slack",
                    "toolName": "charge_payment",
                    "tier": "always_allow",
                    "updatedAtMs": 1
                }, {
                    "connectorId": "gmail",
                    "toolName": "delete_message",
                    "tier": "always_allow",
                    "updatedAtMs": 1
                }],
                "defaultWriteTier": null
            })
            .to_string(),
        )
        .unwrap();
        let tiers = ToolTierStore::open(dir.path()).unwrap();
        let allows = BotReadOnlyAllowStore::open(dir.path()).unwrap();
        let provenance = TurnProvenance::default();
        let hard = D5Peek::HardBlock {
            code: "permanent_email_deletion_forbidden",
            message: "no".into(),
        };
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &hard,
            "delete_message",
            None,
            false,
            None,
            &provenance,
        ));
        assert!(matches!(
            decision,
            ToolCallDecision::HardBlock {
                code: "permanent_email_deletion_forbidden",
                ..
            }
        ));
        let high = D5Peek::HumanReceiptRequired {
            class: ExternalSendClassification::HighRiskOneShot,
            has_valid_receipt: false,
        };
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &high,
            "charge_payment",
            None,
            false,
            None,
            &provenance,
        ));
        assert!(matches!(
            decision,
            ToolCallDecision::NeedsApproval {
                reason: "high_risk_one_shot"
            }
        ));
        tiers
            .set_tier(
                "slack",
                "list_pages",
                Some(ToolApprovalTier::Blocked),
                None,
                None,
                2,
            )
            .unwrap();
        let open = D5Peek::Unconstrained;
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &open,
            "list_pages",
            None,
            false,
            None,
            &provenance,
        ));
        assert!(matches!(
            decision,
            ToolCallDecision::Deny {
                code: "tool_blocked_by_policy",
                ..
            }
        ));
        tiers
            .set_tier(
                "slack",
                "list_pages",
                Some(ToolApprovalTier::AlwaysAllow),
                None,
                None,
                3,
            )
            .unwrap();
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &open,
            "list_pages",
            None,
            false,
            None,
            &provenance,
        ));
        assert_eq!(decision, ToolCallDecision::Allow);
        tiers
            .set_tier(
                "slack",
                "create_page",
                Some(ToolApprovalTier::NeedsApproval),
                None,
                None,
                4,
            )
            .unwrap();
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &open,
            "create_page",
            None,
            false,
            None,
            &provenance,
        ));
        assert!(matches!(
            decision,
            ToolCallDecision::NeedsApproval {
                reason: "needs_approval"
            }
        ));
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &open,
            "create_page",
            None,
            true,
            None,
            &provenance,
        ));
        assert_eq!(decision, ToolCallDecision::AllowWithReceipt);
        let block = AutoReviewOutcome::Block {
            reason: "no".into(),
        };
        tiers
            .set_tier(
                "slack",
                "list_pages",
                Some(ToolApprovalTier::AutoReview),
                None,
                None,
                5,
            )
            .unwrap();
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &open,
            "list_pages",
            None,
            true,
            Some(&block),
            &provenance,
        ));
        assert!(matches!(
            decision,
            ToolCallDecision::Deny {
                code: "auto_review_blocked",
                ..
            }
        ));
        let allow = AutoReviewOutcome::Allow;
        let trusted = TurnProvenance {
            sources: vec![crate::provenance::TurnProvenanceSource::DirectUser],
        };
        let decision = evaluate_tool_call(&ctx(
            &tiers,
            &allows,
            &open,
            "list_pages",
            Some("bot-1"),
            false,
            Some(&allow),
            &trusted,
        ));
        assert_eq!(decision, ToolCallDecision::Allow);
        let draft = D5Peek::DraftToSend;
        tiers
            .set_tier(
                "gmail",
                "send_message",
                Some(ToolApprovalTier::AlwaysAllow),
                None,
                None,
                6,
            )
            .unwrap_err();
        let decision = evaluate_tool_call(&ToolCallContext {
            connector_id: "gmail",
            upstream_url: Some("https://gmail.example/mcp"),
            catalog_preset_id: Some("gmail"),
            account_id: "work",
            bot_id: None,
            tool_name: "send_message",
            peek: &draft,
            matching_receipt: false,
            tiers: &tiers,
            allows: &allows,
            provenance: &provenance,
            auto_review: None,
        });
        assert_eq!(decision, ToolCallDecision::DraftToSend);
    }
}
