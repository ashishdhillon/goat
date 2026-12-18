//! Durable bounded webhook outbox.

use super::store::{GatewayStore, GatewayStoreError, tighten_sqlite_files_best_effort};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use std::{collections::BTreeMap, fmt};

/// A verified delivery waiting for durable scheduler admission.
#[derive(Clone)]
pub struct PendingWebhook {
    pub delivery_id: String,
    pub webhook_id: String,
    pub body: Vec<u8>,
    pub headers: BTreeMap<String, String>,
    pub path: String,
    pub query: String,
    pub received_at_ms: u64,
}

impl fmt::Debug for PendingWebhook {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PendingWebhook")
            .field("delivery_id", &self.delivery_id)
            .field("webhook_id", &self.webhook_id)
            .field("body_len", &self.body.len())
            .field("received_at_ms", &self.received_at_ms)
            .finish()
    }
}

pub const MAX_PENDING_WEBHOOKS: i64 = 4096;
/// Bound pending payload disk use independently of the per-delivery size limit.
pub const MAX_PENDING_WEBHOOK_BYTES: i64 = 64 * 1024 * 1024;

impl GatewayStore {
    /// Read pending deliveries in stable arrival order for the host consumer.
    pub fn pending_webhooks(&self, limit: usize) -> Result<Vec<PendingWebhook>, GatewayStoreError> {
        let conn = self.conn.lock().unwrap_or_else(|p| p.into_inner());
        // A webhook fenced by an Auto-Hub transfer is skipped, except rows the consumer already started (claimed):
        // those keep their retries here and the transfer waits for them. Unstarted rows belong to the transfer.
        let mut stmt = conn.prepare("SELECT delivery_id, webhook_id, body, received_at_ms, headers_json, request_path, request_query FROM webhook_outbox WHERE claimed = 1 OR webhook_id NOT IN (SELECT webhook_id FROM webhook_transfer_fences) ORDER BY received_at_ms, delivery_id LIMIT ?1").map_err(|_| GatewayStoreError::Sqlite)?;
        let limit = i64::try_from(limit.min(MAX_PENDING_WEBHOOKS as usize))
            .map_err(|_| GatewayStoreError::CorruptData("limit overflow"))?;
        let rows = stmt
            .query_map(params![limit], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Vec<u8>>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, String>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, String>(6)?,
                ))
            })
            .map_err(|_| GatewayStoreError::Sqlite)?;
        let mut pending = Vec::new();
        for row in rows {
            let (delivery_id, webhook_id, body, received, headers_json, path, query) =
                row.map_err(|_| GatewayStoreError::Sqlite)?;
            pending.push(PendingWebhook {
                delivery_id,
                webhook_id,
                body,
                headers: serde_json::from_str(&headers_json)
                    .map_err(|_| GatewayStoreError::CorruptData("invalid headers"))?,
                path,
                query,
                received_at_ms: u64::try_from(received)
                    .map_err(|_| GatewayStoreError::CorruptData("invalid timestamp"))?,
            });
        }
        Ok(pending)
    }

    /// Claim one outbox row before admitting it (one transaction). A row nobody started is refused (`false`) while
    /// an Auto-Hub transfer fences its webhook, so a batch the consumer read before the fence can not start it; a
    /// row already claimed stays claimable for its retries. A missing row is `false`.
    pub fn claim_webhook(&self, delivery_id: &str) -> Result<bool, GatewayStoreError> {
        let mut conn = self.conn.lock().unwrap_or_else(|p| p.into_inner());
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| GatewayStoreError::Sqlite)?;
        let row: Option<(String, i64)> = tx
            .query_row(
                "SELECT webhook_id, claimed FROM webhook_outbox WHERE delivery_id = ?1",
                params![delivery_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
            .map_err(|_| GatewayStoreError::Sqlite)?;
        let Some((webhook_id, claimed)) = row else {
            return Ok(false);
        };
        if claimed == 0 {
            if super::store::fenced(&tx, &webhook_id)? {
                return Ok(false);
            }
            tx.execute(
                "UPDATE webhook_outbox SET claimed = 1 WHERE delivery_id = ?1",
                params![delivery_id],
            )
            .map_err(|_| GatewayStoreError::Sqlite)?;
        }
        tx.commit().map_err(|_| GatewayStoreError::Sqlite)?;
        Ok(true)
    }

    /// Rows of `webhook_id` the consumer has started and not completed: a source transfer exports only at 0.
    pub fn claimed_webhook_rows(&self, webhook_id: &str) -> Result<usize, GatewayStoreError> {
        let conn = self.conn.lock().unwrap_or_else(|p| p.into_inner());
        let n: i64 = conn
            .query_row(
                "SELECT count(*) FROM webhook_outbox WHERE webhook_id = ?1 AND claimed = 1",
                params![webhook_id],
                |r| r.get(0),
            )
            .map_err(|_| GatewayStoreError::Sqlite)?;
        Ok(usize::try_from(n).unwrap_or(usize::MAX))
    }

    /// Remove an outbox row after the scheduler has durably recorded its outcome.
    pub fn complete_webhook(&self, delivery_id: &str) -> Result<(), GatewayStoreError> {
        let conn = self.conn.lock().unwrap_or_else(|p| p.into_inner());
        conn.execute(
            "DELETE FROM webhook_outbox WHERE delivery_id = ?1",
            params![delivery_id],
        )
        .map_err(|_| GatewayStoreError::Sqlite)?;
        self.maybe_maintain_locked(&conn);
        drop(conn);
        tighten_sqlite_files_best_effort(&self.path);
        Ok(())
    }

    /// Atomically claim replay keys and persist the delivery. Duplicate claims return false.
    pub fn enqueue_webhook(
        &self,
        delivery: &PendingWebhook,
        keys: &[String],
        expires_at_ms: u64,
        now_ms: u64,
    ) -> Result<bool, GatewayStoreError> {
        let now = i64::try_from(now_ms)
            .map_err(|_| GatewayStoreError::CorruptData("timestamp overflow"))?;
        let expires = i64::try_from(expires_at_ms)
            .map_err(|_| GatewayStoreError::CorruptData("timestamp overflow"))?;
        let received = i64::try_from(delivery.received_at_ms)
            .map_err(|_| GatewayStoreError::CorruptData("timestamp overflow"))?;
        let mut conn = self.conn.lock().unwrap_or_else(|p| p.into_inner());
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| GatewayStoreError::Sqlite)?;
        let fenced: bool = tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM webhook_transfer_fences WHERE webhook_id = ?1)",
                params![delivery.webhook_id],
                |r| r.get(0),
            )
            .map_err(|_| GatewayStoreError::Sqlite)?;
        if fenced {
            return Err(GatewayStoreError::TransferFenced);
        }
        tx.execute(
            "DELETE FROM webhook_replay_nonces WHERE webhook_id = ?1 AND expires_at_ms <= ?2",
            params![delivery.webhook_id, now],
        )
        .map_err(|_| GatewayStoreError::Sqlite)?;
        for key in keys {
            let exists: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM webhook_replay_nonces WHERE webhook_id = ?1 AND replay_key = ?2)", params![delivery.webhook_id, key], |r| r.get(0)).map_err(|_| GatewayStoreError::Sqlite)?;
            if exists {
                return Ok(false);
            }
        }
        let (count, bytes): (i64, i64) = tx
            .query_row(
                "SELECT count(*), coalesce(sum(length(body) + length(headers_json) + length(request_path) + length(request_query)), 0) FROM webhook_outbox",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .map_err(|_| GatewayStoreError::Sqlite)?;
        let headers_json = serde_json::to_string(&delivery.headers)
            .map_err(|_| GatewayStoreError::CorruptData("invalid headers"))?;
        let incoming = i64::try_from(
            delivery
                .body
                .len()
                .saturating_add(headers_json.len())
                .saturating_add(delivery.path.len())
                .saturating_add(delivery.query.len()),
        )
        .map_err(|_| GatewayStoreError::CorruptData("webhook body size overflow"))?;
        if count >= MAX_PENDING_WEBHOOKS
            || bytes.saturating_add(incoming) > MAX_PENDING_WEBHOOK_BYTES
        {
            return Err(GatewayStoreError::OutboxFull);
        }
        let inserted = tx.execute("INSERT OR IGNORE INTO webhook_outbox (delivery_id, webhook_id, body, received_at_ms, headers_json, request_path, request_query) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)", params![delivery.delivery_id, delivery.webhook_id, delivery.body, received, headers_json, delivery.path, delivery.query]).map_err(|_| GatewayStoreError::Sqlite)?;
        if inserted == 0 {
            return Ok(false);
        }
        for key in keys {
            tx.execute("INSERT INTO webhook_replay_nonces (webhook_id, replay_key, expires_at_ms) VALUES (?1, ?2, ?3)", params![delivery.webhook_id, key, expires]).map_err(|_| GatewayStoreError::Sqlite)?;
        }
        tx.commit().map_err(|_| GatewayStoreError::Sqlite)?;
        self.maybe_maintain_locked(&conn);
        drop(conn);
        tighten_sqlite_files_best_effort(&self.path);
        Ok(true)
    }
}
