//! Durable publication intents, quota reservations and request replay ledger.
use goat2_contracts::{
    PUBLISH_MAX_ACCOUNT_BYTES, PUBLISH_MAX_APPS, PUBLISH_MAX_SNAPSHOT_BYTES, PublishQuotaView,
    PublishedAppSummary, PublishedSnapshotState,
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use std::{path::Path, sync::Mutex};

#[derive(Debug, PartialEq, Eq)]
pub enum RequestState {
    New,
    InFlight,
    Done(String),
}

pub struct PublishIndex {
    conn: Mutex<Connection>,
}

impl PublishIndex {
    pub fn open(data_dir: &Path) -> Result<Self, String> {
        let data_dir = std::fs::canonicalize(data_dir).map_err(|_| "publish_index_directory")?;
        let dir = data_dir.join("artifacts");
        std::fs::create_dir_all(&dir).map_err(|_| "publish_index_directory")?;
        let path = dir.join("published-index.sqlite");
        for candidate in [
            &dir,
            &path,
            &path.with_extension("sqlite-wal"),
            &path.with_extension("sqlite-shm"),
        ] {
            if let Ok(metadata) = std::fs::symlink_metadata(candidate)
                && metadata.file_type().is_symlink()
            {
                return Err("publish_index_io".into());
            }
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
                .map_err(|_| "publish_index_io")?;
            let file = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(false)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&path)
                .map_err(|_| "publish_index_io")?;
            file.set_permissions(std::fs::Permissions::from_mode(0o600))
                .map_err(|_| "publish_index_io")?;
        }
        let conn = Connection::open_with_flags(
            &path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE
                | rusqlite::OpenFlags::SQLITE_OPEN_CREATE
                | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .map_err(|_| "publish_index_open")?;
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
          CREATE TABLE IF NOT EXISTS snapshots (snapshot_id TEXT PRIMARY KEY, approval_id TEXT UNIQUE NOT NULL, account_id TEXT NOT NULL, owner_session_id TEXT NOT NULL, state TEXT NOT NULL, bytes INTEGER NOT NULL, summary_json TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS publish_requests (client_request_id TEXT PRIMARY KEY, frame_kind TEXT NOT NULL, args_sha256 TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('in_flight','done')), reply_json TEXT);").map_err(|_| "publish_index_schema")?;
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }
    pub fn reserve(
        &self,
        account: &str,
        approval: &str,
        owner_session_id: &str,
        summary: &PublishedAppSummary,
    ) -> Result<(), String> {
        if summary.state != PublishedSnapshotState::Pending
            || summary.published_bytes > PUBLISH_MAX_SNAPSHOT_BYTES
        {
            return Err("invalid_request".into());
        }
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let (apps, bytes): (u32, i64) = tx.query_row("SELECT COUNT(*), COALESCE(SUM(bytes),0) FROM snapshots WHERE account_id=?1 AND state != 'revoked'", [account], |r| Ok((r.get(0)?,r.get(1)?))).map_err(|_| "publish_index_io")?;
        super::quota::check_reservation(
            apps,
            u64::try_from(bytes).map_err(|_| "publish_index_corrupt")?,
            summary.published_bytes,
        )
        .map_err(str::to_owned)?;
        let json = serde_json::to_string(summary).map_err(|_| "publish_index_io")?;
        tx.execute(
            "INSERT INTO snapshots VALUES (?1,?2,?3,?4,'pending',?5,?6)",
            params![
                summary.snapshot_id.as_str(),
                approval,
                account,
                owner_session_id,
                i64::try_from(summary.published_bytes).map_err(|_| "invalid_request")?,
                json
            ],
        )
        .map_err(|_| "invalid_request")?;
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn list(&self, account: &str) -> Result<Vec<PublishedAppSummary>, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let mut stmt = c
            .prepare("SELECT summary_json FROM snapshots WHERE account_id=?1 ORDER BY rowid")
            .map_err(|_| "publish_index_io")?;
        let rows = stmt
            .query_map([account], |r| r.get::<_, String>(0))
            .map_err(|_| "publish_index_io")?;
        rows.map(|r| {
            serde_json::from_str(&r.map_err(|_| "publish_index_io")?)
                .map_err(|_| "publish_index_corrupt".into())
        })
        .collect()
    }
    pub fn all(&self) -> Result<Vec<(String, PublishedAppSummary)>, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let mut stmt = c
            .prepare("SELECT account_id, summary_json FROM snapshots ORDER BY rowid")
            .map_err(|_| "publish_index_io")?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .map_err(|_| "publish_index_io")?;
        rows.map(|row| {
            let (account, json) = row.map_err(|_| "publish_index_io")?;
            Ok((
                account,
                serde_json::from_str(&json).map_err(|_| "publish_index_corrupt")?,
            ))
        })
        .collect()
    }
    pub fn update_active(&self, summary: &PublishedAppSummary) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let n = c
            .execute(
                "UPDATE snapshots SET summary_json=?1 WHERE snapshot_id=?2 AND state='active'",
                params![
                    serde_json::to_string(summary).map_err(|_| "publish_index_io")?,
                    summary.snapshot_id.as_str()
                ],
            )
            .map_err(|_| "publish_index_io")?;
        if n != 1 {
            return Err("invalid_transition".into());
        }
        Ok(())
    }
    pub fn quota(&self, account: &str) -> Result<PublishQuotaView, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let (apps, bytes): (u32, i64) = c.query_row("SELECT COUNT(*), COALESCE(SUM(bytes),0) FROM snapshots WHERE account_id=?1 AND state != 'revoked'", [account], |r| Ok((r.get(0)?,r.get(1)?))).map_err(|_| "publish_index_io")?;
        Ok(PublishQuotaView {
            apps,
            apps_max: PUBLISH_MAX_APPS,
            bytes: u64::try_from(bytes).map_err(|_| "publish_index_corrupt")?,
            bytes_max: PUBLISH_MAX_ACCOUNT_BYTES,
            snapshot_max: PUBLISH_MAX_SNAPSHOT_BYTES,
        })
    }
    pub fn transition(
        &self,
        summary: &PublishedAppSummary,
        from: PublishedSnapshotState,
    ) -> Result<(), String> {
        let legal = matches!(
            (from, summary.state),
            (
                PublishedSnapshotState::Pending,
                PublishedSnapshotState::Active | PublishedSnapshotState::Revoked
            ) | (
                PublishedSnapshotState::Active,
                PublishedSnapshotState::Revoking
            ) | (
                PublishedSnapshotState::Revoking,
                PublishedSnapshotState::Revoked
            )
        );
        if !legal {
            return Err("invalid_transition".into());
        }
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let state = |s| match s {
            PublishedSnapshotState::Pending => "pending",
            PublishedSnapshotState::Active => "active",
            PublishedSnapshotState::Revoking => "revoking",
            PublishedSnapshotState::Revoked => "revoked",
        };
        let n = c
            .execute(
                "UPDATE snapshots SET state=?1, summary_json=?2 WHERE snapshot_id=?3 AND state=?4",
                params![
                    state(summary.state),
                    serde_json::to_string(summary).map_err(|_| "publish_index_io")?,
                    summary.snapshot_id.as_str(),
                    state(from)
                ],
            )
            .map_err(|_| "publish_index_io")?;
        if n != 1 {
            return Err("invalid_transition".into());
        }
        Ok(())
    }
    /// Reserve a request ID atomically; returns its saved reply, or None while in flight.
    pub fn begin_request(&self, id: &str, kind: &str, hash: &str) -> Result<RequestState, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let inserted = c
            .execute(
                "INSERT OR IGNORE INTO publish_requests VALUES (?1,?2,?3,'in_flight',NULL)",
                params![id, kind, hash],
            )
            .map_err(|_| "publish_index_io")?;
        let (old_kind, old_hash, reply): (String,String,Option<String>) = c.query_row("SELECT frame_kind,args_sha256,reply_json FROM publish_requests WHERE client_request_id=?1", [id], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(|_| "publish_index_io")?;
        if old_kind != kind || old_hash != hash {
            return Err("idempotency_key_reused".into());
        }
        Ok(if inserted == 1 {
            RequestState::New
        } else if let Some(reply) = reply {
            RequestState::Done(reply)
        } else {
            RequestState::InFlight
        })
    }
    pub fn interrupt_requests(&self) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let reply = serde_json::to_string(&Result::<PublishedAppSummary, String>::Err(
            "publish_interrupted".into(),
        ))
        .map_err(|_| "publish_index_io")?;
        c.execute(
            "UPDATE publish_requests SET state='done', reply_json=?1 WHERE state='in_flight'",
            [reply],
        )
        .map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn finish_request(&self, id: &str, reply: &str) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        if c.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE client_request_id=?1 AND state='in_flight'", params![id,reply]).map_err(|_| "publish_index_io")? != 1 { return Err("invalid_request".into()); }
        Ok(())
    }
    pub fn by_approval(
        &self,
        approval: &str,
        owner_session_id: &str,
    ) -> Result<Option<PublishedAppSummary>, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let json: Option<String> = c
            .query_row(
                "SELECT summary_json FROM snapshots WHERE approval_id=?1 AND owner_session_id=?2",
                params![approval, owner_session_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(|_| "publish_index_io")?;
        json.map(|s| serde_json::from_str(&s).map_err(|_| "publish_index_corrupt".into()))
            .transpose()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use goat2_contracts::{
        ArtifactId, ArtifactPublishVisibility, ArtifactVersionId, PublishedSnapshotId,
    };
    fn row() -> PublishedAppSummary {
        PublishedAppSummary {
            snapshot_id: PublishedSnapshotId::new("pub_11111111111111111111111111111111"),
            artifact_id: ArtifactId::new("art_11111111111111111111111111111111"),
            version_id: ArtifactVersionId::new("artv_11111111111111111111111111111111"),
            version: 1,
            title: "safe".into(),
            visibility: ArtifactPublishVisibility::AnyoneWithLink,
            state: PublishedSnapshotState::Pending,
            url: None,
            created_at_ms: 1,
            expires_at_ms: 2,
            published_bytes: 10,
        }
    }
    #[test]
    fn quota_state_machine_and_request_replay_are_durable() {
        let dir = tempfile::tempdir().unwrap();
        let index = PublishIndex::open(dir.path()).unwrap();
        let mut s = row();
        index.reserve("a", "approval", "session", &s).unwrap();
        assert_eq!(index.quota("a").unwrap().apps, 1);
        assert!(index.reserve("a", "approval", "session", &s).is_err());
        s.state = PublishedSnapshotState::Revoking;
        assert!(
            index
                .transition(&s, PublishedSnapshotState::Pending)
                .is_err()
        );
        s.state = PublishedSnapshotState::Active;
        index
            .transition(&s, PublishedSnapshotState::Pending)
            .unwrap();
        s.state = PublishedSnapshotState::Revoked;
        assert!(
            index
                .transition(&s, PublishedSnapshotState::Active)
                .is_err()
        );
        s.state = PublishedSnapshotState::Revoking;
        index
            .transition(&s, PublishedSnapshotState::Active)
            .unwrap();
        assert_eq!(index.quota("a").unwrap().apps, 1);
        s.state = PublishedSnapshotState::Revoked;
        index
            .transition(&s, PublishedSnapshotState::Revoking)
            .unwrap();
        assert_eq!(index.quota("a").unwrap().apps, 0);
        assert_eq!(
            index.begin_request("request", "publish", "hash").unwrap(),
            RequestState::New
        );
        assert_eq!(
            index.begin_request("request", "publish", "hash").unwrap(),
            RequestState::InFlight
        );
        assert!(
            index
                .begin_request("request", "publish", "different")
                .is_err()
        );
        index.finish_request("request", "reply").unwrap();
        drop(index);
        let index = PublishIndex::open(dir.path()).unwrap();
        assert_eq!(
            index.begin_request("request", "publish", "hash").unwrap(),
            RequestState::Done("reply".into())
        );
        assert_eq!(index.by_approval("approval", "other").unwrap(), None);
        assert_eq!(index.by_approval("approval", "session").unwrap(), Some(s));
    }
}
