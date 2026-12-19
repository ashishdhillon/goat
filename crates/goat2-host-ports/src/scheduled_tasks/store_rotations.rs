//! The signing-secret rotation last applied to each webhook routine (W2-B09,
//! `rotate_scheduled_task_webhook_token`). Stored in the same transaction as the routine's new
//! secret digest, so a request's retry can tell whether that request rotated the routine even after
//! a later desktop save changed the secret again.

use rusqlite::{OptionalExtension, params};

use super::{ScheduleStore, db_err};
use crate::scheduled_tasks::{ScheduleError, TaskRecord};

impl ScheduleStore {
    /// Store `task` (its new secret digest) and record `request_id` as the rotation applied to it,
    /// in one transaction: both land or neither does. Skips the capture-arm bookkeeping of
    /// [ScheduleStore::update_task]; a rotation never changes the schedule's capture state.
    pub fn apply_webhook_secret_rotation(
        &mut self,
        task: &TaskRecord,
        request_id: &str,
    ) -> Result<(), ScheduleError> {
        self.conn.execute_batch("BEGIN IMMEDIATE").map_err(db_err)?;
        let applied = self.update_task_row(task).and_then(|()| {
            self.conn
                .execute(
                    "INSERT INTO webhook_secret_rotations (task_id, request_id) VALUES (?1, ?2)
                     ON CONFLICT(task_id) DO UPDATE SET request_id = excluded.request_id",
                    params![task.id, request_id],
                )
                .map(drop)
                .map_err(db_err)
        });
        let committed = applied.and_then(|()| self.conn.execute_batch("COMMIT").map_err(db_err));
        if committed.is_err() && !self.conn.is_autocommit() {
            let _ = self.conn.execute_batch("ROLLBACK");
        }
        committed
    }

    /// The request id of the rotation last applied to webhook routine `task_id`, if any.
    pub fn applied_webhook_secret_rotation(
        &self,
        task_id: &str,
    ) -> Result<Option<String>, ScheduleError> {
        self.conn
            .query_row(
                "SELECT request_id FROM webhook_secret_rotations WHERE task_id = ?1",
                params![task_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(db_err)
    }
}
