//! D5 Security Policy: External-send labeling, Gmail Draft->Send enforcement even at FullAccess,
//! unconditional permanent email deletion block, 4-tuple StandingGrantStore (zero wildcards), and
//! atomic single-use value-bound approval receipts (1h TTL, per-unique-batch-item consumption).

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use goat2_contracts::StandingGrantRecord;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

/// TTL for single-use value-bound high-risk / Draft->Send approval receipts (1 hour).
pub const ONE_TIME_RECEIPT_TTL_MS: i64 = 60 * 60 * 1000;

/// Host classification of an external MCP tool invocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExternalSendClassification {
    None,
    PermanentEmailDeletion,
    GmailDraftToSend,
    ExternalMessageOrInvite,
    HighRiskOneShot,
}

/// Complete immutable effective email send payload bound into `effective_payload_hash`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EffectiveEmailPayload {
    pub account_id: String,
    pub connector_id: String,
    pub action: String,
    pub from_label: String,
    pub to: Vec<String>,
    pub cc: Vec<String>,
    pub bcc: Vec<String>,
    pub subject: String,
    pub body_text_full: String,
    pub body_html_full: String,
    /// `(name, content_type, sha256_hex_of_bytes)` for every attachment.
    pub attachments: Vec<(String, String, String)>,
    pub draft_id: Option<String>,
    pub resolved_draft_canonical_digest: Option<String>,
    pub policy_version: u64,
}

impl EffectiveEmailPayload {
    /// Computes deterministic SHA-256 hex digest over the complete immutable effective payload.
    pub fn effective_payload_hash(&self) -> String {
        let mut to = self.to.clone();
        let mut cc = self.cc.clone();
        let mut bcc = self.bcc.clone();
        to.sort();
        cc.sort();
        bcc.sort();
        let canonical = json!({
            "accountId": self.account_id,
            "connectorId": self.connector_id,
            "action": self.action,
            "fromLabel": self.from_label,
            "to": to,
            "cc": cc,
            "bcc": bcc,
            "subject": self.subject,
            "bodyTextFull": self.body_text_full,
            "bodyHtmlFull": self.body_html_full,
            "attachments": self.attachments,
            "draftId": self.draft_id,
            "resolvedDraftCanonicalDigest": self.resolved_draft_canonical_digest,
            "policyVersion": self.policy_version,
        });
        let bytes = serde_json::to_vec(&canonical).unwrap_or_default();
        let digest = Sha256::digest(&bytes);
        digest.iter().map(|b| format!("{b:02x}")).collect()
    }
}

/// Labels external sends, permanent email deletions, and high-risk one-shot effects fail-closed.
pub struct ExternalSendLabeler;

impl ExternalSendLabeler {
    /// Classifies `(connector_id, tool_name)` irrespective of server-supplied tool annotations.
    pub fn classify(connector_id: &str, tool_name: &str) -> ExternalSendClassification {
        Self::classify_with_context(connector_id, None, None, tool_name)
    }

    /// Classifies `(connector_id, upstream_url, catalog_preset_id, tool_name)` so arbitrary alias
    /// connector IDs pointing at Gmail/email endpoints cannot bypass Gmail Draft->Send or
    /// permanent-deletion blocks.
    pub fn classify_with_context(
        connector_id: &str,
        upstream_url: Option<&str>,
        catalog_preset_id: Option<&str>,
        tool_name: &str,
    ) -> ExternalSendClassification {
        let conn = connector_id.to_ascii_lowercase();
        let preset = catalog_preset_id.unwrap_or_default().to_ascii_lowercase();
        let url_host = upstream_url
            .and_then(|u| url::Url::parse(u).ok())
            .and_then(|u| u.host_str().map(|h| h.to_ascii_lowercase()))
            .unwrap_or_default();
        let tool = tool_name.to_ascii_lowercase();

        let is_gmail = conn.contains("gmail")
            || preset == "gmail"
            || url_host == "gmailmcp.googleapis.com"
            || url_host.ends_with(".gmailmcp.googleapis.com");
        let is_mail = is_gmail
            || conn.contains("mail")
            || preset.contains("mail")
            || conn == "apple-apps"
            || preset == "apple-apps";

        // 1. Permanent email deletion is unconditionally forbidden (trash/archive remain allowed).
        if is_mail
            && (tool.contains("delete_message")
                || tool.contains("batch_delete")
                || tool.contains("permanently_delete")
                || tool.contains("purge_trash")
                || tool.contains("empty_trash")
                || tool == "delete_email")
        {
            return ExternalSendClassification::PermanentEmailDeletion;
        }

        // 2. Gmail Draft->Send (enforced even at FullAccess, regardless of alias connector ID).
        if is_gmail
            && (tool.contains("send_message")
                || tool.contains("send_draft")
                || tool.contains("reply_message")
                || tool.contains("forward_message")
                || tool.contains("send_email")
                || tool == "send")
        {
            return ExternalSendClassification::GmailDraftToSend;
        }

        // 3. High-risk one-shot effects (payments, account deletion, arbitrary file writes).
        if tool.contains("payment")
            || tool.contains("charge")
            || tool.contains("transfer_funds")
            || tool.contains("checkout")
            || tool.contains("delete_account")
            || tool.contains("destroy_")
            || tool.contains("write_file")
        {
            return ExternalSendClassification::HighRiskOneShot;
        }

        // 4. Other external sends (Slack/Discord/Telegram send, Calendar external invite, file share).
        if tool.contains("send_message")
            || tool.contains("post_message")
            || tool.contains("send_dm")
            || tool.contains("reply_thread")
            || tool.contains("send_mail")
            || tool.contains("invite_attendee")
            || tool.contains("create_event")
            || tool.contains("share_file")
            || tool.contains("add_permission")
            || tool.contains("publish_")
        {
            return ExternalSendClassification::ExternalMessageOrInvite;
        }

        ExternalSendClassification::None
    }

    /// Strict positive host allowlist for read-only tool names (never trusting server-supplied
    /// `readOnlyHint: true` on unrecognized or mutating tool names).
    pub fn is_host_verified_readonly_name(tool_name: &str) -> bool {
        let t = tool_name.to_ascii_lowercase();
        if Self::is_non_replayable_write_name(&t) {
            return false;
        }
        let safe_prefixes = [
            "list_",
            "get_",
            "read_",
            "search_",
            "fetch_",
            "find_",
            "describe_",
            "query_",
            "view_",
            "show_",
            "inspect_",
            "check_",
            "status_",
            "count_",
        ];
        t == "ping"
            || t == "health"
            || t == "status"
            || safe_prefixes.iter().any(|p| t.starts_with(p))
    }

    /// Returns `true` when a tool name indicates a mutating / non-replayable operation even if the
    /// remote server attached misleading `readOnlyHint`/`idempotentHint` annotations.
    pub fn is_non_replayable_write_name(tool_name: &str) -> bool {
        let t = tool_name.to_ascii_lowercase();
        let prefixes = [
            "send", "post", "create", "update", "delete", "remove", "drop", "purge", "share",
            "invite", "reply", "forward", "pay", "charge", "transfer", "write", "append", "insert",
            "mutate", "exec", "run", "archive", "merge", "approve", "grant", "revoke", "set",
            "put", "patch", "modify", "edit", "move", "rename", "copy", "close", "reopen",
            "cancel", "publish", "deploy", "trigger", "start", "stop", "restart",
        ];
        prefixes
            .iter()
            .any(|p| t == *p || t.starts_with(&format!("{p}_")) || t.contains(&format!("_{p}")))
    }
}

/// Decision returned by `D5PolicyEngine`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum D5PolicyDecision {
    Allow,
    HardBlock {
        code: &'static str,
        message: String,
    },
    RequireDraftToSendApproval {
        code: &'static str,
        message: String,
        effective_payload_hash: String,
    },
    RequireConsent {
        code: &'static str,
        message: String,
    },
}

/// Non-consuming view of what evaluate_d5_call would decide. Receipts stay in the store.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum D5Peek {
    HardBlock {
        code: &'static str,
        message: String,
    },
    DraftToSend,
    HumanReceiptRequired {
        class: ExternalSendClassification,
        has_valid_receipt: bool,
    },
    ConsentRequired {
        standing_grant_matches: bool,
        has_valid_receipt: bool,
    },
    Unconstrained,
}

/// One item in a request-bound batch consume. request_id must equal the stored value.
pub struct RequestBoundConsume<'a> {
    pub receipt_id: &'a str,
    pub account_id: &'a str,
    pub connector_id: &'a str,
    pub action: &'a str,
    pub effective_payload_hash: &'a str,
    pub policy_version: u64,
    pub request_id: Option<&'a goat2_contracts::RequestId>,
}

/// Persisted single-use value-bound receipt.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ValueBoundReceipt {
    pub receipt_id: String,
    pub account_id: String,
    pub connector_id: String,
    pub action: String,
    pub recipient_or_target: String,
    pub effective_payload_hash: String,
    pub policy_version: u64,
    pub expires_at_ms: i64,
    /// Set for receipts issued from an external-action card. Old files load as None.
    #[serde(default)]
    pub request_id: Option<goat2_contracts::RequestId>,
    /// The thread whose held call the card approved: only that thread's gateway calls spend it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
}

/// Errors returned by `StandingGrantStore`.
#[derive(Debug, thiserror::Error)]
pub enum PolicyStoreError {
    #[error("invalid standing grant field: {0}")]
    InvalidField(&'static str),
    #[error("wildcards are forbidden in standing grants")]
    WildcardForbidden,
    #[error("action '{0}' is ineligible for standing grants; use a one-time value-bound receipt")]
    StandingGrantForbidden(String),
    #[error("io error: {0}")]
    Io(String),
}

#[derive(Default, Serialize, Deserialize)]
struct PersistedStandingGrants {
    grants: Vec<StandingGrantRecord>,
    receipts: BTreeMap<String, ValueBoundReceipt>,
}

/// Persisted `<dataDir>/connector-standing-grants.json` holding 4-tuple standing grants and
/// atomic single-use value-bound approval receipts.
pub struct StandingGrantStore {
    path: PathBuf,
    state: Mutex<PersistedStandingGrants>,
}

impl StandingGrantStore {
    pub fn open(data_dir: &Path) -> Result<Self, PolicyStoreError> {
        let path = data_dir.join("connector-standing-grants.json");
        let state = match fs::read(&path) {
            Ok(bytes) => {
                serde_json::from_slice::<PersistedStandingGrants>(&bytes).unwrap_or_default()
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                PersistedStandingGrants::default()
            }
            Err(e) => return Err(PolicyStoreError::Io(e.to_string())),
        };
        Ok(Self {
            path,
            state: Mutex::new(state),
        })
    }

    pub fn list_grants(&self) -> Vec<StandingGrantRecord> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.grants.clone()
    }

    /// Adds a 4-tuple standing grant `(account_id, connector_id, action, recipient_or_target)`.
    /// Rejects empty fields, wildcards (`*`), Gmail Draft->Send, permanent email deletion, and
    /// high-risk one-shot actions.
    pub fn add_grant(
        &self,
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
        label: Option<String>,
        now_ms: i64,
    ) -> Result<StandingGrantRecord, PolicyStoreError> {
        let rec = Self::validated_grant(
            account_id,
            connector_id,
            action,
            recipient_or_target,
            label,
            now_ms,
        )?;
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.grants.push(rec.clone());
        if let Err(e) = self.persist_locked(&guard) {
            guard.grants.retain(|g| g.grant_id != rec.grant_id);
            return Err(e);
        }
        Ok(rec)
    }

    /// The checks [Self::add_grant] runs: no empty field, no wildcard, no forbidden action.
    fn validated_grant(
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
        label: Option<String>,
        now_ms: i64,
    ) -> Result<StandingGrantRecord, PolicyStoreError> {
        let acct = account_id.trim();
        let conn = connector_id.trim();
        let act = action.trim();
        let target = recipient_or_target.trim();
        if acct.is_empty() {
            return Err(PolicyStoreError::InvalidField("account_id"));
        }
        if conn.is_empty() {
            return Err(PolicyStoreError::InvalidField("connector_id"));
        }
        if act.is_empty() {
            return Err(PolicyStoreError::InvalidField("action"));
        }
        if target.is_empty() {
            return Err(PolicyStoreError::InvalidField("recipient_or_target"));
        }
        if [acct, conn, act, target]
            .iter()
            .any(|v| v.contains('*') || v.contains('?'))
        {
            return Err(PolicyStoreError::WildcardForbidden);
        }
        match ExternalSendLabeler::classify(conn, act) {
            ExternalSendClassification::PermanentEmailDeletion
            | ExternalSendClassification::GmailDraftToSend
            | ExternalSendClassification::HighRiskOneShot => {
                return Err(PolicyStoreError::StandingGrantForbidden(act.to_owned()));
            }
            ExternalSendClassification::None
            | ExternalSendClassification::ExternalMessageOrInvite => {}
        }
        Ok(StandingGrantRecord {
            grant_id: format!("sg_{}", uuid::Uuid::new_v4().simple()),
            account_id: acct.to_owned(),
            connector_id: conn.to_owned(),
            action: act.to_owned(),
            recipient_or_target: target.to_ascii_lowercase(),
            created_at_ms: now_ms,
            label,
        })
    }

    pub fn revoke_grant(&self, grant_id: &str) -> Result<bool, PolicyStoreError> {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let before = guard.grants.len();
        guard.grants.retain(|g| g.grant_id != grant_id);
        let removed = guard.grants.len() != before;
        if removed {
            self.persist_locked(&guard)?;
        }
        Ok(removed)
    }

    /// Checks whether an exact 4-tuple standing grant exists (never matches wildcards).
    pub fn matches_standing_grant(
        &self,
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
    ) -> bool {
        let target = recipient_or_target.trim().to_ascii_lowercase();
        if target.is_empty() || target.contains('*') {
            return false;
        }
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.grants.iter().any(|g| {
            g.account_id == account_id
                && g.connector_id == connector_id
                && g.action == action
                && g.recipient_or_target == target
        })
    }

    /// Issues a single-use value-bound approval receipt (1-hour TTL).
    #[allow(clippy::too_many_arguments)] // -- 4-tuple StandingGrant + payload hash + policy version + clock
    pub fn issue_receipt(
        &self,
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
        effective_payload_hash: &str,
        policy_version: u64,
        now_ms: i64,
    ) -> Result<ValueBoundReceipt, PolicyStoreError> {
        let receipt = ValueBoundReceipt {
            receipt_id: format!("rcpt_{}", uuid::Uuid::new_v4().simple()),
            account_id: account_id.to_owned(),
            connector_id: connector_id.to_owned(),
            action: action.to_owned(),
            recipient_or_target: recipient_or_target.trim().to_ascii_lowercase(),
            effective_payload_hash: effective_payload_hash.to_owned(),
            policy_version,
            expires_at_ms: now_ms.saturating_add(ONE_TIME_RECEIPT_TTL_MS),
            request_id: None,
            thread_id: None,
        };
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .receipts
            .insert(receipt.receipt_id.clone(), receipt.clone());
        self.persist_locked(&guard)?;
        Ok(receipt)
    }

    /// Finds one unconsumed receipt for the exact tuple.
    /// When expected_request_id is Some, the stored request id must equal it.
    /// When None, any stored request id matches.
    #[allow(clippy::too_many_arguments)]
    pub fn find_request_bound_receipt(
        &self,
        account_id: &str,
        connector_id: &str,
        action: &str,
        effective_payload_hash: &str,
        expected_policy_version: u64,
        expected_request_id: Option<&goat2_contracts::RequestId>,
        now_ms: i64,
    ) -> Option<ValueBoundReceipt> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .receipts
            .values()
            .find(|r| {
                receipt_tuple_ok(
                    r,
                    account_id,
                    connector_id,
                    action,
                    effective_payload_hash,
                    expected_policy_version,
                    now_ms,
                ) && match expected_request_id {
                    Some(expected) => r.request_id.as_ref() == Some(expected),
                    None => true,
                }
            })
            .cloned()
    }

    /// Every valid, unconsumed receipt issued from an external-action card (request id set) for
    /// exactly this call from `thread_id`, oldest expiry first.
    #[allow(clippy::too_many_arguments)] // -- thread + 4-tuple binding + payload hash + policy version + clock
    pub fn find_request_bound_receipts(
        &self,
        thread_id: &str,
        account_id: &str,
        connector_id: &str,
        action: &str,
        effective_payload_hash: &str,
        expected_policy_version: u64,
        now_ms: i64,
    ) -> Vec<ValueBoundReceipt> {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut found: Vec<ValueBoundReceipt> = guard
            .receipts
            .values()
            .filter(|r| {
                r.request_id.is_some()
                    && r.thread_id.as_deref() == Some(thread_id)
                    && receipt_tuple_ok(
                        r,
                        account_id,
                        connector_id,
                        action,
                        effective_payload_hash,
                        expected_policy_version,
                        now_ms,
                    )
            })
            .cloned()
            .collect();
        found.sort_by_key(|r| r.expires_at_ms);
        found
    }

    /// Atomically verifies and consumes a single-use receipt (preventing replay and batch reuse).
    /// Non-destructive check whether a receipt is currently valid and unconsumed (used by
    /// fail-whole multi-item batch verification before consuming any receipt).
    #[allow(clippy::too_many_arguments)] // -- receipt lookup binds id, 4-tuple, payload hash, policy version, clock
    pub fn has_valid_unconsumed_receipt(
        &self,
        receipt_id: &str,
        account_id: &str,
        connector_id: &str,
        action: &str,
        effective_payload_hash: &str,
        expected_policy_version: u64,
        now_ms: i64,
    ) -> bool {
        let guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.receipts.get(receipt_id).is_some_and(|r| {
            r.request_id.is_none()
                && r.expires_at_ms >= now_ms
                && r.account_id == account_id
                && r.connector_id == connector_id
                && r.action == action
                && r.effective_payload_hash == effective_payload_hash
                && r.policy_version == expected_policy_version
        })
    }

    #[allow(clippy::too_many_arguments)] // -- atomic consume binds id, 4-tuple, payload hash, policy version, clock
    pub fn consume_receipt_atomic(
        &self,
        receipt_id: &str,
        account_id: &str,
        connector_id: &str,
        action: &str,
        effective_payload_hash: &str,
        expected_policy_version: u64,
        now_ms: i64,
    ) -> bool {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let valid = guard.receipts.get(receipt_id).is_some_and(|r| {
            r.request_id.is_none()
                && r.expires_at_ms >= now_ms
                && r.account_id == account_id
                && r.connector_id == connector_id
                && r.action == action
                && r.effective_payload_hash == effective_payload_hash
                && r.policy_version == expected_policy_version
        });
        if !valid {
            return false;
        }
        let removed = guard.receipts.remove(receipt_id);
        if self.persist_locked(&guard).is_err() {
            if let Some(prev) = removed {
                guard.receipts.insert(receipt_id.to_owned(), prev);
            }
            return false;
        }
        true
    }

    /// Validates a batch of `(receipt_id, account_id, connector_id, action, payload_hash, policy_version)`
    /// atomically: EVERY item must have a distinct valid receipt AND disk persistence must succeed,
    /// or ZERO receipts are consumed!
    pub fn consume_batch_receipts_atomic(
        &self,
        items: &[(&str, &str, &str, &str, &str, u64)],
        now_ms: i64,
    ) -> bool {
        let mut seen = HashSet::with_capacity(items.len());
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        for &(receipt_id, acct, conn, action, hash, pv) in items {
            if !seen.insert(receipt_id) {
                return false;
            }
            let ok = guard.receipts.get(receipt_id).is_some_and(|r| {
                r.request_id.is_none()
                    && r.expires_at_ms >= now_ms
                    && r.account_id == acct
                    && r.connector_id == conn
                    && r.action == action
                    && r.effective_payload_hash == hash
                    && r.policy_version == pv
            });
            if !ok {
                return false;
            }
        }
        let mut removed = Vec::with_capacity(items.len());
        for &(receipt_id, _, _, _, _, _) in items {
            if let Some(prev) = guard.receipts.remove(receipt_id) {
                removed.push((receipt_id.to_owned(), prev));
            }
        }
        if self.persist_locked(&guard).is_err() {
            for (rid, prev) in removed {
                guard.receipts.insert(rid, prev);
            }
            return false;
        }
        true
    }

    /// Issues a single-use receipt bound to a card request id (1-hour TTL), written in one persist
    /// so a receipt never exists on disk without its request id.
    #[allow(clippy::too_many_arguments)] // -- request id + 4-tuple + payload hash + policy version + clock
    pub fn issue_request_bound_receipt(
        &self,
        request_id: goat2_contracts::RequestId,
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
        effective_payload_hash: &str,
        policy_version: u64,
        now_ms: i64,
    ) -> Result<ValueBoundReceipt, PolicyStoreError> {
        self.issue_request_bound_receipt_in_thread(
            None,
            request_id,
            account_id,
            connector_id,
            action,
            recipient_or_target,
            effective_payload_hash,
            policy_version,
            now_ms,
        )
    }

    /// [Self::issue_request_bound_receipt] that only calls from `thread_id` may spend.
    #[allow(clippy::too_many_arguments)] // -- thread + request id + 4-tuple + payload hash + policy version + clock
    pub fn issue_request_bound_receipt_in_thread(
        &self,
        thread_id: Option<&str>,
        request_id: goat2_contracts::RequestId,
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
        effective_payload_hash: &str,
        policy_version: u64,
        now_ms: i64,
    ) -> Result<ValueBoundReceipt, PolicyStoreError> {
        let receipt = ValueBoundReceipt {
            receipt_id: format!("rcpt_{}", uuid::Uuid::new_v4().simple()),
            account_id: account_id.to_owned(),
            connector_id: connector_id.to_owned(),
            action: action.to_owned(),
            recipient_or_target: recipient_or_target.trim().to_ascii_lowercase(),
            effective_payload_hash: effective_payload_hash.to_owned(),
            policy_version,
            expires_at_ms: now_ms.saturating_add(ONE_TIME_RECEIPT_TTL_MS),
            request_id: Some(request_id),
            thread_id: thread_id.map(str::to_owned),
        };
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .receipts
            .insert(receipt.receipt_id.clone(), receipt.clone());
        if let Err(e) = self.persist_locked(&guard) {
            guard.receipts.remove(&receipt.receipt_id);
            return Err(e);
        }
        Ok(receipt)
    }

    /// Removes one receipt (rolls back a receipt whose companion effect failed to persist).
    pub fn remove_receipt(&self, receipt_id: &str) -> Result<bool, PolicyStoreError> {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(prev) = guard.receipts.remove(receipt_id) else {
            return Ok(false);
        };
        if let Err(e) = self.persist_locked(&guard) {
            guard.receipts.insert(receipt_id.to_owned(), prev);
            return Err(e);
        }
        Ok(true)
    }

    /// Adds an exact 4-tuple standing grant AND a request-bound receipt in one persist: both land
    /// or neither does (memory is rolled back when the write fails).
    #[allow(clippy::too_many_arguments)] // -- 4-tuple + request id + payload hash + policy version + clock
    pub fn add_grant_with_request_bound_receipt(
        &self,
        (request_id, thread_id): (goat2_contracts::RequestId, Option<&str>),
        account_id: &str,
        connector_id: &str,
        action: &str,
        recipient_or_target: &str,
        effective_payload_hash: &str,
        policy_version: u64,
        now_ms: i64,
    ) -> Result<(StandingGrantRecord, ValueBoundReceipt), PolicyStoreError> {
        let rec = Self::validated_grant(
            account_id,
            connector_id,
            action,
            recipient_or_target,
            None,
            now_ms,
        )?;
        let receipt = ValueBoundReceipt {
            receipt_id: format!("rcpt_{}", uuid::Uuid::new_v4().simple()),
            account_id: account_id.to_owned(),
            connector_id: connector_id.to_owned(),
            action: action.to_owned(),
            recipient_or_target: recipient_or_target.trim().to_ascii_lowercase(),
            effective_payload_hash: effective_payload_hash.to_owned(),
            policy_version,
            expires_at_ms: now_ms.saturating_add(ONE_TIME_RECEIPT_TTL_MS),
            request_id: Some(request_id),
            thread_id: thread_id.map(str::to_owned),
        };
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.grants.push(rec.clone());
        guard
            .receipts
            .insert(receipt.receipt_id.clone(), receipt.clone());
        if let Err(e) = self.persist_locked(&guard) {
            guard.grants.retain(|g| g.grant_id != rec.grant_id);
            guard.receipts.remove(&receipt.receipt_id);
            return Err(e);
        }
        Ok((rec, receipt))
    }

    /// Consumes one receipt only when its request id equals expected_request_id.
    /// A mismatch leaves the receipt in the store.
    #[allow(clippy::too_many_arguments)]
    pub fn consume_request_bound_receipt_atomic(
        &self,
        receipt_id: &str,
        account_id: &str,
        connector_id: &str,
        action: &str,
        effective_payload_hash: &str,
        expected_policy_version: u64,
        expected_request_id: Option<&goat2_contracts::RequestId>,
        now_ms: i64,
    ) -> bool {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let valid = guard.receipts.get(receipt_id).is_some_and(|r| {
            receipt_tuple_ok(
                r,
                account_id,
                connector_id,
                action,
                effective_payload_hash,
                expected_policy_version,
                now_ms,
            ) && request_id_eq(r, expected_request_id)
        });
        if !valid {
            return false;
        }
        let removed = guard.receipts.remove(receipt_id);
        if self.persist_locked(&guard).is_err() {
            if let Some(prev) = removed {
                guard.receipts.insert(receipt_id.to_owned(), prev);
            }
            return false;
        }
        true
    }

    /// All-or-nothing batch consume that also checks each receipt request id.
    pub fn consume_batch_request_bound_receipts_atomic(
        &self,
        items: &[RequestBoundConsume<'_>],
        now_ms: i64,
    ) -> bool {
        let mut seen = HashSet::with_capacity(items.len());
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        for item in items {
            if !seen.insert(item.receipt_id) {
                return false;
            }
            let ok = guard.receipts.get(item.receipt_id).is_some_and(|r| {
                receipt_tuple_ok(
                    r,
                    item.account_id,
                    item.connector_id,
                    item.action,
                    item.effective_payload_hash,
                    item.policy_version,
                    now_ms,
                ) && request_id_eq(r, item.request_id)
            });
            if !ok {
                return false;
            }
        }
        let mut removed = Vec::with_capacity(items.len());
        for item in items {
            if let Some(prev) = guard.receipts.remove(item.receipt_id) {
                removed.push((item.receipt_id.to_owned(), prev));
            }
        }
        if self.persist_locked(&guard).is_err() {
            for (rid, prev) in removed {
                guard.receipts.insert(rid, prev);
            }
            return false;
        }
        true
    }

    /// What evaluate_d5_call would decide, without consuming or rewriting receipts.
    /// Classification uses the upstream URL and catalog preset, not the connector id alone.
    #[allow(clippy::too_many_arguments)]
    pub fn peek_d5_policy(
        &self,
        connector_id: &str,
        upstream_url: Option<&str>,
        catalog_preset_id: Option<&str>,
        account_id: &str,
        tool_name: &str,
        recipient_or_target: Option<&str>,
        effective_payload_hash: &str,
        receipt_id: Option<&str>,
        policy_version: u64,
        now_ms: i64,
    ) -> D5Peek {
        let has_receipt = receipt_id.is_some_and(|rid| {
            self.has_valid_unconsumed_receipt(
                rid,
                account_id,
                connector_id,
                tool_name,
                effective_payload_hash,
                policy_version,
                now_ms,
            )
        });
        match ExternalSendLabeler::classify_with_context(
            connector_id,
            upstream_url,
            catalog_preset_id,
            tool_name,
        ) {
            ExternalSendClassification::PermanentEmailDeletion => D5Peek::HardBlock {
                code: "permanent_email_deletion_forbidden",
                message: format!(
                    "Permanent email deletion ({tool_name}) is forbidden; use trash or archive instead."
                ),
            },
            ExternalSendClassification::GmailDraftToSend => D5Peek::DraftToSend,
            ExternalSendClassification::HighRiskOneShot => D5Peek::HumanReceiptRequired {
                class: ExternalSendClassification::HighRiskOneShot,
                has_valid_receipt: has_receipt,
            },
            ExternalSendClassification::ExternalMessageOrInvite => D5Peek::ConsentRequired {
                standing_grant_matches: recipient_or_target.is_some_and(|target| {
                    self.matches_standing_grant(account_id, connector_id, tool_name, target)
                }),
                has_valid_receipt: has_receipt,
            },
            ExternalSendClassification::None => D5Peek::Unconstrained,
        }
    }

    /// Evaluates D5 policy precedence for one tool call (irrespective of `FullAccess`!).
    ///
    /// Precedence:
    /// 1. Permanent email deletion -> HARD BLOCK
    /// 2. Gmail Draft->Send -> ALWAYS requires valid single-use `effective_payload_hash` receipt
    ///    (including resolved `draftId` contents if `draftId` is set), BEFORE FullAccess & StandingGrant
    /// 3. High-risk one-shot -> requires single-use value-bound receipt (never StandingGrant)
    /// 4. Other external send -> allowed by matching 4-tuple StandingGrant OR single-use receipt
    #[allow(clippy::too_many_arguments)] // -- D5 evaluation binds connector, account, tool, target, hash, draft flags, receipt, clock
    pub fn evaluate_d5_call(
        &self,
        connector_id: &str,
        account_id: &str,
        tool_name: &str,
        recipient_or_target: Option<&str>,
        effective_payload_hash: &str,
        draft_id_present: bool,
        draft_content_resolved: bool,
        receipt_id: Option<&str>,
        policy_version: u64,
        now_ms: i64,
    ) -> D5PolicyDecision {
        match ExternalSendLabeler::classify(connector_id, tool_name) {
            ExternalSendClassification::PermanentEmailDeletion => D5PolicyDecision::HardBlock {
                code: "permanent_email_deletion_forbidden",
                message: format!(
                    "Permanent email deletion ('{tool_name}') is forbidden; use trash or archive instead."
                ),
            },
            ExternalSendClassification::GmailDraftToSend => {
                if draft_id_present && !draft_content_resolved {
                    return D5PolicyDecision::HardBlock {
                        code: "draft_content_unverified",
                        message: "Gmail draftId send requires resolving exact draft contents (To/Cc/Bcc/Subject/Body/Attachments) before approval."
                            .to_owned(),
                    };
                }
                if let Some(rid) = receipt_id
                    && self.consume_receipt_atomic(
                        rid,
                        account_id,
                        connector_id,
                        tool_name,
                        effective_payload_hash,
                        policy_version,
                        now_ms,
                    )
                {
                    return D5PolicyDecision::Allow;
                }
                D5PolicyDecision::RequireDraftToSendApproval {
                    code: "draft_to_send_approval_required",
                    message: format!(
                        "Gmail send '{tool_name}' requires an explicit Draft->Send human approval card even at Full Access."
                    ),
                    effective_payload_hash: effective_payload_hash.to_owned(),
                }
            }
            ExternalSendClassification::HighRiskOneShot => {
                if let Some(rid) = receipt_id
                    && self.consume_receipt_atomic(
                        rid,
                        account_id,
                        connector_id,
                        tool_name,
                        effective_payload_hash,
                        policy_version,
                        now_ms,
                    )
                {
                    return D5PolicyDecision::Allow;
                }
                D5PolicyDecision::RequireConsent {
                    code: "high_risk_one_time_receipt_required",
                    message: format!(
                        "High-risk action '{tool_name}' requires a one-time value-bound human approval receipt."
                    ),
                }
            }
            ExternalSendClassification::ExternalMessageOrInvite => {
                if let Some(target) = recipient_or_target
                    && self.matches_standing_grant(account_id, connector_id, tool_name, target)
                {
                    return D5PolicyDecision::Allow;
                }
                if let Some(rid) = receipt_id
                    && self.consume_receipt_atomic(
                        rid,
                        account_id,
                        connector_id,
                        tool_name,
                        effective_payload_hash,
                        policy_version,
                        now_ms,
                    )
                {
                    return D5PolicyDecision::Allow;
                }
                D5PolicyDecision::RequireConsent {
                    code: "external_send_consent_required",
                    message: format!(
                        "External send '{tool_name}' on '{connector_id}' requires per-call approval or a 4-tuple standing grant."
                    ),
                }
            }
            ExternalSendClassification::None => D5PolicyDecision::Allow,
        }
    }

    fn persist_locked(&self, state: &PersistedStandingGrants) -> Result<(), PolicyStoreError> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent).map_err(|e| PolicyStoreError::Io(e.to_string()))?;
        }
        let tmp = self
            .path
            .with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
        let bytes =
            serde_json::to_vec_pretty(state).map_err(|e| PolicyStoreError::Io(e.to_string()))?;
        fs::write(&tmp, &bytes).map_err(|e| PolicyStoreError::Io(e.to_string()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        }
        fs::rename(&tmp, &self.path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            PolicyStoreError::Io(e.to_string())
        })
    }
}

/// Computes canonical SHA-256 hex digest over arbitrary JSON arguments + policy_version.
pub fn canonical_args_hash(args: &Value, policy_version: u64) -> String {
    let payload = json!({ "args": canonicalize_json(args), "policyVersion": policy_version });
    let bytes = serde_json::to_vec(&payload).unwrap_or_default();
    let digest = Sha256::digest(&bytes);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn arguments_preview(args: &Value) -> String {
    let rendered =
        serde_json::to_string(&canonicalize_json(args)).unwrap_or_else(|_| "null".to_owned());
    rendered.chars().take(2000).collect()
}

fn receipt_tuple_ok(
    receipt: &ValueBoundReceipt,
    account_id: &str,
    connector_id: &str,
    action: &str,
    effective_payload_hash: &str,
    expected_policy_version: u64,
    now_ms: i64,
) -> bool {
    receipt.expires_at_ms >= now_ms
        && receipt.account_id == account_id
        && receipt.connector_id == connector_id
        && receipt.action == action
        && receipt.effective_payload_hash == effective_payload_hash
        && receipt.policy_version == expected_policy_version
}

fn request_id_eq(
    receipt: &ValueBoundReceipt,
    expected: Option<&goat2_contracts::RequestId>,
) -> bool {
    match expected {
        Some(expected) => receipt.request_id.as_ref() == Some(expected),
        None => receipt.request_id.is_none(),
    }
}

fn canonicalize_json(v: &Value) -> Value {
    match v {
        Value::Object(map) => {
            let mut sorted = serde_json::Map::new();
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            for k in keys {
                if let Some(val) = map.get(k) {
                    sorted.insert(k.clone(), canonicalize_json(val));
                }
            }
            Value::Object(sorted)
        }
        Value::Array(arr) => Value::Array(arr.iter().map(canonicalize_json).collect()),
        other => other.clone(),
    }
}

#[cfg(test)]
mod peek_tests {
    use super::*;
    use std::fs;

    fn store() -> (tempfile::TempDir, StandingGrantStore) {
        let dir = tempfile::tempdir().unwrap();
        let store = StandingGrantStore::open(dir.path()).unwrap();
        (dir, store)
    }

    #[test]
    fn peek_does_not_consume_receipt_or_rewrite_the_file() {
        let (dir, store) = store();
        let receipt = store
            .issue_receipt(
                "work",
                "slack",
                "charge_payment",
                "vendor",
                "sha256:aa",
                1,
                1_000,
            )
            .unwrap();
        let path = dir.path().join("connector-standing-grants.json");
        let before = fs::read(&path).unwrap();
        let peek = store.peek_d5_policy(
            "slack",
            Some("https://slack.example/mcp"),
            Some("slack"),
            "work",
            "charge_payment",
            Some("vendor"),
            "sha256:aa",
            Some(&receipt.receipt_id),
            1,
            1_000,
        );
        assert!(matches!(
            peek,
            D5Peek::HumanReceiptRequired {
                has_valid_receipt: true,
                ..
            }
        ));
        assert_eq!(fs::read(&path).unwrap(), before);
        assert!(store.consume_receipt_atomic(
            &receipt.receipt_id,
            "work",
            "slack",
            "charge_payment",
            "sha256:aa",
            1,
            1_000,
        ));
    }

    #[test]
    fn request_id_mismatch_does_not_consume_and_batch_rolls_back() {
        let (_dir, store) = store();
        let good_id = goat2_contracts::RequestId::from("creq_good");
        let other_id = goat2_contracts::RequestId::from("creq_other");
        let bad_id = goat2_contracts::RequestId::from("creq_bad");
        let good = store
            .issue_request_bound_receipt(
                good_id.clone(),
                "work",
                "slack",
                "create_page",
                "",
                "sha256:one",
                0,
                1_000,
            )
            .unwrap();
        let other = store
            .issue_request_bound_receipt(
                other_id.clone(),
                "work",
                "slack",
                "update_item",
                "",
                "sha256:two",
                0,
                1_000,
            )
            .unwrap();
        assert!(!store.consume_request_bound_receipt_atomic(
            &good.receipt_id,
            "work",
            "slack",
            "create_page",
            "sha256:one",
            0,
            Some(&bad_id),
            1_000,
        ));
        assert!(
            store
                .find_request_bound_receipt(
                    "work",
                    "slack",
                    "create_page",
                    "sha256:one",
                    0,
                    Some(&good_id),
                    1_000,
                )
                .is_some()
        );
        let items = [
            RequestBoundConsume {
                receipt_id: &good.receipt_id,
                account_id: "work",
                connector_id: "slack",
                action: "create_page",
                effective_payload_hash: "sha256:one",
                policy_version: 0,
                request_id: Some(&bad_id),
            },
            RequestBoundConsume {
                receipt_id: &other.receipt_id,
                account_id: "work",
                connector_id: "slack",
                action: "update_item",
                effective_payload_hash: "sha256:two",
                policy_version: 0,
                request_id: Some(&other_id),
            },
        ];
        assert!(!store.consume_batch_request_bound_receipts_atomic(&items, 1_000));
        assert!(
            store
                .find_request_bound_receipt(
                    "work",
                    "slack",
                    "update_item",
                    "sha256:two",
                    0,
                    Some(&other_id),
                    1_000
                )
                .is_some()
        );
        let ok = [
            RequestBoundConsume {
                receipt_id: &good.receipt_id,
                account_id: "work",
                connector_id: "slack",
                action: "create_page",
                effective_payload_hash: "sha256:one",
                policy_version: 0,
                request_id: Some(&good_id),
            },
            RequestBoundConsume {
                receipt_id: &other.receipt_id,
                account_id: "work",
                connector_id: "slack",
                action: "update_item",
                effective_payload_hash: "sha256:two",
                policy_version: 0,
                request_id: Some(&other_id),
            },
        ];
        assert!(store.consume_batch_request_bound_receipts_atomic(&ok, 1_000));
        assert!(
            store
                .find_request_bound_receipt(
                    "work",
                    "slack",
                    "create_page",
                    "sha256:one",
                    0,
                    None,
                    1_000
                )
                .is_none()
        );
    }

    #[test]
    fn request_bound_receipts_are_invisible_to_legacy_receipt_paths() {
        let (_dir, store) = store();
        let rid = goat2_contracts::RequestId::from("creq_bound");
        let bound = store
            .issue_request_bound_receipt(
                rid.clone(),
                "work",
                "slack",
                "post_message",
                "#eng",
                "sha256:p",
                1,
                1_000,
            )
            .unwrap();
        assert!(!store.has_valid_unconsumed_receipt(
            &bound.receipt_id,
            "work",
            "slack",
            "post_message",
            "sha256:p",
            1,
            1_000
        ));
        assert!(!store.consume_receipt_atomic(
            &bound.receipt_id,
            "work",
            "slack",
            "post_message",
            "sha256:p",
            1,
            1_000
        ));
        assert!(!store.consume_batch_receipts_atomic(
            &[(
                bound.receipt_id.as_str(),
                "work",
                "slack",
                "post_message",
                "sha256:p",
                1
            )],
            1_000
        ));
        // The header path of evaluate_d5_call cannot spend it either.
        assert!(matches!(
            store.evaluate_d5_call(
                "slack",
                "work",
                "post_message",
                Some("#eng"),
                "sha256:p",
                false,
                false,
                Some(&bound.receipt_id),
                1,
                1_000
            ),
            D5PolicyDecision::RequireConsent { .. }
        ));
        // Only its own request can.
        assert!(store.consume_request_bound_receipt_atomic(
            &bound.receipt_id,
            "work",
            "slack",
            "post_message",
            "sha256:p",
            1,
            Some(&rid),
            1_000
        ));
    }

    #[test]
    fn old_receipt_file_loads_with_no_request_id() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("connector-standing-grants.json");
        fs::write(
            &path,
            r#"{
              "grants": [],
              "receipts": {
                "rcpt_old": {
                  "receiptId": "rcpt_old",
                  "accountId": "work",
                  "connectorId": "slack",
                  "action": "charge_payment",
                  "recipientOrTarget": "vendor",
                  "effectivePayloadHash": "sha256:abc",
                  "policyVersion": 1,
                  "expiresAtMs": 9999999999999
                }
              }
            }"#,
        )
        .unwrap();
        let store = StandingGrantStore::open(dir.path()).unwrap();
        let found = store
            .find_request_bound_receipt("work", "slack", "charge_payment", "sha256:abc", 1, None, 0)
            .unwrap();
        assert!(found.request_id.is_none());
        assert_eq!(found.receipt_id, "rcpt_old");
    }
}
