//! Typed chat approvals: a person answers the one approval card they see by typing a short word
//! ("yes", "승인", "no", "거절") instead of tapping the card (lane W2-B12, backlog B-12).
//!
//! Safety rules, all fail closed (any doubt leaves the card for a tap):
//! - Exact match only on the normalized text (trim, strip trailing "." and "!", lowercase).
//!   Extra words or "yes?" are a normal message, sent by the client with `send_input`.
//! - Two separate identity gates: the input must be person-composed
//!   ([goat2_host_ports::connectors::provenance::is_person_composed_input]) AND it must come from a
//!   live owner session (the owner's local app, or a listed owner-paired phone vetted by the ws
//!   layer). Temporary web sessions, non-owner phones, other machines, agents and MCP never answer
//!   from chat. Messenger channels stay off ([ALLOW_CHANNEL_CHAT_APPROVAL]).
//! - Inside the thread's actor (serialized with every request open and close) the thread must
//!   have exactly one open request, and the client's binding (request id, content hash, card
//!   revision, expiry) must equal the host's own record of it, and it must not be past its expiry.
//! - Only plain approvals qualify ([ineligible_reason]): never secrets, sign-ins, handoffs,
//!   unknown kinds, computer-use app grants, phone waits, bot escalations, connector installs,
//!   permanent email deletion, email sends, high-risk one-shot actions, or anything naming a
//!   person-only setting ([goat2_host_ports::control::settings::is_person_only]).
//! - The answer is a single-use `accept` or `decline` of that one request. It never creates a
//!   standing grant, an "always allow", or an accept-for-session.

use goat2_contracts::{
    CHAT_APPROVAL_WINDOW_MS, ChatApprovalTargetBinding, InputSource, RequestKind, RequestOpened,
    RequestOutcome,
};
use goat2_host_ports::connectors::policy::{ExternalSendClassification, ExternalSendLabeler};
use sha2::{Digest, Sha256};

/// Messenger channels (Slack, Discord, Telegram, ...) never answer an approval from chat.
pub const ALLOW_CHANNEL_CHAT_APPROVAL: bool = false;

/// Shown when the binding no longer matches, or the card cannot be answered from chat.
pub const CARD_CHANGED: &str = "Approval card changed; tap the card to review.";

/// Words that accept the card (after [normalize]).
pub const APPROVE_WORDS: [&str; 9] = [
    "yes", "y", "yep", "approve", "approved", "승인", "허용", "응", "ㅇㅇ",
];
/// Words that decline the card (after [normalize]).
pub const DENY_WORDS: [&str; 6] = ["no", "n", "deny", "reject", "거절", "취소"];

/// Trim, strip trailing "." and "!", lowercase.
pub fn normalize(text: &str) -> String {
    text.trim()
        .trim_end_matches(['.', '!'])
        .trim_end()
        .to_lowercase()
}

/// The single-use outcome an exact approval or denial word means; `None` for anything else.
pub fn classify(text: &str) -> Option<RequestOutcome> {
    let word = normalize(text);
    if APPROVE_WORDS.contains(&word.as_str()) {
        Some(RequestOutcome::Accept)
    } else if DENY_WORDS.contains(&word.as_str()) {
        Some(RequestOutcome::Decline)
    } else {
        None
    }
}

/// Who sent the chat approval, as the connection layer proved it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChatApprovalCaller {
    /// The owner's own app on this machine (the token-authenticated local UI connection).
    LocalOwnerApp,
    /// A listed phone paired with owner trust, still admitted (checked by the ws layer per frame).
    OwnerPhone,
    /// Anything else: another machine, MCP, an agent, a temporary web session, a non-owner phone.
    Other,
}

/// `"sha256:"` + hex SHA-256 of the compact JSON array
/// `[requestId, kind, summary, context ?? "", itemId ?? "", expiresAt ?? ""]`.
pub fn content_hash(request: &RequestOpened) -> String {
    let kind = serde_json::to_value(&request.kind).unwrap_or(serde_json::Value::Null);
    let canonical = serde_json::json!([
        request.request_id.as_str(),
        kind,
        request.summary,
        request.context.as_deref().unwrap_or(""),
        request.item_id.as_ref().map(|i| i.as_str()).unwrap_or(""),
        request.expires_at.as_deref().unwrap_or(""),
    ]);
    let bytes = serde_json::to_vec(&canonical).unwrap_or_default();
    let digest = Sha256::digest(&bytes);
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    format!("sha256:{hex}")
}

/// The request's `openedAt` in Unix milliseconds; `None` when unknown or before 1970.
pub fn card_revision(request: &RequestOpened) -> Option<u64> {
    let ms = goat2_engine_api::time::parse_rfc3339_ms(request.opened_at.as_deref()?)?;
    u64::try_from(ms).ok()
}

/// `expiresAt` in Unix milliseconds, or `openedAt` plus [CHAT_APPROVAL_WINDOW_MS].
pub fn expires_at_ms(request: &RequestOpened) -> Option<i64> {
    match request.expires_at.as_deref() {
        Some(at) => goat2_engine_api::time::parse_rfc3339_ms(at),
        None => {
            let opened = i64::try_from(card_revision(request)?).ok()?;
            opened.checked_add(CHAT_APPROVAL_WINDOW_MS)
        }
    }
}

/// The binding a client that rendered `request` sends.
pub fn binding_for(request: &RequestOpened) -> Option<ChatApprovalTargetBinding> {
    Some(ChatApprovalTargetBinding {
        request_id: request.request_id.clone(),
        approval_content_hash: content_hash(request),
        card_revision: card_revision(request)?,
        expires_at_ms: expires_at_ms(request)?,
    })
}

/// Words in the request's text and card that could name what it approves.
fn request_tokens(request: &RequestOpened) -> Vec<String> {
    let mut texts = vec![request.summary.clone()];
    texts.extend(request.context.clone());
    if let Some(item) = &request.item
        && let Ok(json) = serde_json::to_string(item)
    {
        texts.push(json);
    }
    if let Some(meta) = &request.code_cell_approval
        && let Ok(json) = serde_json::to_string(meta)
    {
        texts.push(json);
    }
    let mut out = Vec::new();
    for text in texts {
        for token in
            text.split(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | ':')))
        {
            let token = token.trim_matches(['.', ':', '-']);
            if !token.is_empty() {
                out.push(token.to_owned());
            }
        }
    }
    out
}

/// A connector tool named by a token: `mcp__<server>__<tool>`, `<server>__<tool>` or a bare tool name.
fn token_classification(token: &str) -> ExternalSendClassification {
    let lower = token.to_ascii_lowercase();
    let stripped = lower.strip_prefix("mcp__").unwrap_or(&lower);
    let (server, tool) = match stripped.split_once("__") {
        Some((server, tool)) => (server, tool),
        None => match stripped.split_once('.') {
            Some((server, tool)) if !server.is_empty() && !tool.is_empty() => (server, tool),
            _ => ("", stripped),
        },
    };
    ExternalSendLabeler::classify(server, tool)
}

/// Why `request` cannot be answered from chat by `caller`; `None` when it can.
pub fn ineligible_reason(
    thread_id: &goat2_contracts::ThreadId,
    request: &RequestOpened,
    caller: ChatApprovalCaller,
) -> Option<&'static str> {
    // Explicit allowlist of kinds: only a plain approval. Secret, Signin, Handoff, Unknown and
    // every other kind are excluded unconditionally.
    if request.kind != RequestKind::Approval {
        return Some("only an approval can be answered from chat");
    }
    if request.computer_use_app.is_some()
        || crate::cua::desk::is_person_cua_card(thread_id, request)
    {
        return Some("computer use grants need a tap");
    }
    if crate::core::phone_wait_auth::phone_device(request).is_some() {
        return Some("phone authentication waits need a tap");
    }
    // Bot escalations are only ever answered by the local person through the escalation path
    // (which runs the approved delivery); chat answers none of them, local or not.
    if crate::bot::escalation::is_request(&request.request_id) {
        return Some("a bot escalation needs a tap");
    }
    if caller == ChatApprovalCaller::Other {
        return Some("chat approval needs the owner's app or owner phone");
    }
    for token in request_tokens(request) {
        if goat2_host_ports::control::settings::is_person_only(&token) {
            return Some("a person-only setting needs a tap");
        }
        let lower = token.to_ascii_lowercase();
        if lower.contains("connector.install")
            || lower.contains("connector_install")
            || lower.contains("connectors.install")
            || lower.contains("install_preview")
        {
            return Some("a connector install needs a tap");
        }
        match token_classification(&token) {
            ExternalSendClassification::PermanentEmailDeletion
            | ExternalSendClassification::GmailDraftToSend
            | ExternalSendClassification::HighRiskOneShot => {
                return Some("this action needs a tap");
            }
            ExternalSendClassification::None
            | ExternalSendClassification::ExternalMessageOrInvite => {}
        }
    }
    None
}

/// The chat approval command as the actor receives it.
#[derive(Debug, Clone)]
pub struct ChatApprovalCommand {
    pub text: String,
    pub binding: ChatApprovalTargetBinding,
    pub caller: ChatApprovalCaller,
    /// Gate 1a inputs: who authored the text.
    pub source: InputSource,
    pub created_by: Option<goat2_contracts::Actor>,
    pub sender_thread_id: Option<goat2_contracts::ThreadId>,
    pub creation_source: Option<goat2_contracts::CreationSource>,
}

/// Why the actor refused a chat approval.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChatApprovalRefusal {
    /// Not exactly one approval or denial word: send it as a normal message.
    NotAPhrase,
    /// Not the owner's person-composed input from an owner session.
    NotOwner,
    /// The binding does not match the one open request, or it cannot be answered from chat.
    CardChanged(&'static str),
}

/// Gate checks that need no thread state: the word, both identity gates.
pub fn precheck(cmd: &ChatApprovalCommand) -> Result<RequestOutcome, ChatApprovalRefusal> {
    let outcome = classify(&cmd.text).ok_or(ChatApprovalRefusal::NotAPhrase)?;
    // Gate 1a: a person typed it.
    if !goat2_host_ports::connectors::provenance::is_person_composed_input(
        &cmd.source,
        cmd.created_by.as_ref(),
        cmd.sender_thread_id.as_ref(),
        cmd.creation_source.as_ref(),
    ) {
        return Err(ChatApprovalRefusal::NotOwner);
    }
    // Channel messages are person-written too, but never approve from chat.
    if !matches!(cmd.source, InputSource::User) && !ALLOW_CHANNEL_CHAT_APPROVAL {
        return Err(ChatApprovalRefusal::NotOwner);
    }
    // Gate 1b: a live owner session proved by the connection layer.
    if !matches!(
        cmd.caller,
        ChatApprovalCaller::LocalOwnerApp | ChatApprovalCaller::OwnerPhone
    ) {
        return Err(ChatApprovalRefusal::NotOwner);
    }
    Ok(outcome)
}

/// The authoritative match against the thread's open requests (run inside the actor).
pub fn match_open_request<'a>(
    thread_id: &goat2_contracts::ThreadId,
    open_requests: &'a [RequestOpened],
    binding: &ChatApprovalTargetBinding,
    caller: ChatApprovalCaller,
    now_ms: i64,
) -> Result<&'a RequestOpened, ChatApprovalRefusal> {
    let [request] = open_requests else {
        return Err(ChatApprovalRefusal::CardChanged(
            "the thread must show exactly one open request",
        ));
    };
    if request.request_id != binding.request_id {
        return Err(ChatApprovalRefusal::CardChanged("another request is open"));
    }
    if content_hash(request) != binding.approval_content_hash {
        return Err(ChatApprovalRefusal::CardChanged(
            "the card's content changed",
        ));
    }
    let Some(revision) = card_revision(request) else {
        return Err(ChatApprovalRefusal::CardChanged(
            "the card has no opening time",
        ));
    };
    if revision != binding.card_revision {
        return Err(ChatApprovalRefusal::CardChanged("the card was reopened"));
    }
    // No request newer than the bound revision (a single open request already implies it; kept
    // explicit so a future change to the count rule cannot drop it).
    if open_requests
        .iter()
        .any(|r| card_revision(r).is_none_or(|rev| rev > binding.card_revision))
    {
        return Err(ChatApprovalRefusal::CardChanged("a newer request is open"));
    }
    let Some(expires) = expires_at_ms(request) else {
        return Err(ChatApprovalRefusal::CardChanged("the card has no expiry"));
    };
    if expires != binding.expires_at_ms {
        return Err(ChatApprovalRefusal::CardChanged(
            "the card's expiry changed",
        ));
    }
    if now_ms > expires {
        return Err(ChatApprovalRefusal::CardChanged("the card expired"));
    }
    if let Some(why) = ineligible_reason(thread_id, request, caller) {
        return Err(ChatApprovalRefusal::CardChanged(why));
    }
    Ok(request)
}

fn refusal_for(refused: ChatApprovalRefusal) -> crate::core::actor::Refusal {
    use crate::api::Reason;
    match refused {
        ChatApprovalRefusal::NotAPhrase => crate::core::actor::Refusal::new(
            Reason::InvalidParams,
            "not an approval or denial word; send it as a message",
        ),
        ChatApprovalRefusal::NotOwner => crate::core::actor::Refusal::new(
            Reason::NotAllowed,
            "chat approval works only in your own GOAT app or on your owner phone",
        ),
        ChatApprovalRefusal::CardChanged(_) => {
            crate::core::actor::Refusal::new(Reason::InvalidRequest, CARD_CHANGED)
        }
    }
}

impl super::Actor {
    /// Answers the thread's single open approval from a typed word, or refuses without effect.
    pub(super) async fn chat_approve(
        &mut self,
        cmd: ChatApprovalCommand,
    ) -> Result<RequestOutcome, crate::core::actor::Refusal> {
        let outcome = precheck(&cmd).map_err(refusal_for)?;
        let fold = self.host.inner.store.fold(&self.id).ok_or_else(|| {
            crate::core::actor::Refusal::new(crate::api::Reason::ThreadNotFound, "thread not found")
        })?;
        let request = match match_open_request(
            &self.id,
            &fold.open_requests,
            &cmd.binding,
            cmd.caller,
            goat2_engine_api::time::now_ms(),
        ) {
            Ok(request) => request.clone(),
            Err(refused) => {
                if let ChatApprovalRefusal::CardChanged(why) = &refused {
                    tracing::info!(thread = %self.id, why, "chat approval refused");
                }
                return Err(refusal_for(refused));
            }
        };
        self.resolve(super::Resolution {
            request_id: request.request_id,
            outcome: outcome.clone(),
            option_id: None,
            text: None,
            answers: None,
            answered_by: None,
        })
        .await?;
        Ok(outcome)
    }
}
