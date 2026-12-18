use crate::core::Host;
use crate::team_routines::MAX_STEP_OUTPUT_BYTES;
use goat2_contracts::{LogEvent, RunId, ThreadId, TurnItemBody};
use goat2_secret_redaction::redact_text;

pub(crate) fn read_redacted_last_assistant_output(
    host: &Host,
    tid: &ThreadId,
    run_id: &RunId,
) -> Option<String> {
    let last = host.store().last_seq(tid)?;
    let (lines, _) = host
        .store()
        .read_page(tid, last.saturating_add(1), 64)
        .ok()?;
    let values = host.approval_values();
    for line in lines.iter().rev() {
        if let LogEvent::ItemCompleted(done) = &line.event
            && &done.run_id == run_id
            && done.item.parent_item_id.is_none()
            && let TurnItemBody::AssistantMessage { text, .. } = &done.item.body
        {
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                let pass1 = redact_text(&values.redact(trimmed));
                let bounded = goat2_contracts::text::clamp_bytes(&pass1, MAX_STEP_OUTPUT_BYTES);
                return Some(redact_text(&values.redact(&bounded)));
            }
        }
    }
    None
}
