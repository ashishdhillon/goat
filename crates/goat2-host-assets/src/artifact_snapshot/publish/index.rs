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

pub type VisibilityIntent = (
    String,
    String,
    goat2_contracts::ArtifactPublishVisibility,
    bool,
    i64,
);

pub struct PublishIndex {
    conn: Mutex<Connection>,
    replay_key: ring::hmac::Key,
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
        let mut conn = Connection::open_with_flags(
            &path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE
                | rusqlite::OpenFlags::SQLITE_OPEN_CREATE
                | rusqlite::OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .map_err(|_| "publish_index_open")?;
        conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
          CREATE TABLE IF NOT EXISTS snapshots (snapshot_id TEXT PRIMARY KEY, approval_id TEXT UNIQUE NOT NULL, account_id TEXT NOT NULL, owner_session_id TEXT NOT NULL, state TEXT NOT NULL, bytes INTEGER NOT NULL, summary_json TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS publish_requests (client_request_id TEXT PRIMARY KEY, frame_kind TEXT NOT NULL, args_sha256 TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('in_flight','done')), reply_json TEXT);
          CREATE TABLE IF NOT EXISTS visibility_intents (snapshot_id TEXT PRIMARY KEY, request_id TEXT NOT NULL, target_json TEXT NOT NULL, passcode_supplied INTEGER NOT NULL, needs_passcode INTEGER NOT NULL DEFAULT 0);").map_err(|_| "publish_index_schema")?;
        let migration = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_schema")?;
        let has_cleanup: bool = migration
            .prepare(
                "SELECT name FROM pragma_table_info('snapshots') WHERE name='cleanup_required'",
            )
            .map_err(|_| "publish_index_schema")?
            .exists([])
            .map_err(|_| "publish_index_schema")?;
        if !has_cleanup {
            migration
                .execute(
                    "ALTER TABLE snapshots ADD COLUMN cleanup_required INTEGER NOT NULL DEFAULT 0",
                    [],
                )
                .map_err(|_| "publish_index_schema")?;
        }
        let has_destination = migration
            .prepare("SELECT name FROM pragma_table_info('snapshots') WHERE name='destination'")
            .map_err(|_| "publish_index_schema")?
            .exists([])
            .map_err(|_| "publish_index_schema")?;
        if !has_destination {
            migration
                .execute("ALTER TABLE snapshots ADD COLUMN destination TEXT", [])
                .map_err(|_| "publish_index_schema")?;
        }
        let has_request_snapshot = migration
            .prepare(
                "SELECT name FROM pragma_table_info('publish_requests') WHERE name='snapshot_id'",
            )
            .map_err(|_| "publish_index_schema")?
            .exists([])
            .map_err(|_| "publish_index_schema")?;
        if !has_request_snapshot {
            migration
                .execute(
                    "ALTER TABLE publish_requests ADD COLUMN snapshot_id TEXT",
                    [],
                )
                .map_err(|_| "publish_index_schema")?;
        }
        for (table, column) in [
            ("snapshots", "visibility_seq"),
            ("visibility_intents", "seq"),
        ] {
            let exists = migration
                .prepare(&format!(
                    "SELECT name FROM pragma_table_info('{table}') WHERE name='{column}'"
                ))
                .map_err(|_| "publish_index_schema")?
                .exists([])
                .map_err(|_| "publish_index_schema")?;
            if !exists {
                migration
                    .execute(
                        &format!(
                            "ALTER TABLE {table} ADD COLUMN {column} INTEGER NOT NULL DEFAULT 0"
                        ),
                        [],
                    )
                    .map_err(|_| "publish_index_schema")?;
                if table == "visibility_intents" {
                    migration
                        .execute("UPDATE visibility_intents SET seq=1", [])
                        .map_err(|_| "publish_index_schema")?;
                    migration.execute("UPDATE snapshots SET visibility_seq=1 WHERE snapshot_id IN (SELECT snapshot_id FROM visibility_intents)", []).map_err(|_| "publish_index_schema")?;
                }
            }
        }
        migration.commit().map_err(|_| "publish_index_schema")?;
        let key_guard = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let occupied: bool = key_guard
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM snapshots UNION ALL SELECT 1 FROM publish_requests)",
                [],
                |r| r.get(0),
            )
            .map_err(|_| "publish_index_io")?;
        let replay_key = Self::load_replay_key(&dir, occupied)?;
        key_guard.commit().map_err(|_| "publish_index_io")?;
        Ok(Self {
            conn: Mutex::new(conn),
            replay_key,
        })
    }
    fn load_replay_key(dir: &Path, occupied: bool) -> Result<ring::hmac::Key, String> {
        use ring::rand::SecureRandom;
        use std::io::{Read, Write};
        let path = dir.join("publish-replay.key");
        if let Ok(meta) = std::fs::symlink_metadata(&path) {
            if !meta.is_file() {
                return Err("publish_index_io".into());
            }
            if meta.len() != 32 {
                if occupied {
                    return Err("publish_replay_key_corrupt".into());
                }
                let mut suffix = [0u8; 16];
                ring::rand::SystemRandom::new()
                    .fill(&mut suffix)
                    .map_err(|_| "publish_index_io")?;
                let name = suffix
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>();
                std::fs::rename(
                    &path,
                    dir.join(format!("publish-replay.key.corrupt-{name}")),
                )
                .map_err(|_| "publish_index_io")?;
            }
        }
        if !path.exists() {
            let mut key = [0u8; 32];
            ring::rand::SystemRandom::new()
                .fill(&mut key)
                .map_err(|_| "publish_index_io")?;
            let mut nonce = [0u8; 16];
            ring::rand::SystemRandom::new()
                .fill(&mut nonce)
                .map_err(|_| "publish_index_io")?;
            let suffix = nonce.iter().map(|b| format!("{b:02x}")).collect::<String>();
            let temp = dir.join(format!("publish-replay.key.tmp-{suffix}"));
            let mut opts = std::fs::OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
            }
            let result = (|| -> Result<(), String> {
                let mut file = opts.open(&temp).map_err(|_| "publish_index_io")?;
                file.write_all(&key)
                    .and_then(|()| file.sync_all())
                    .map_err(|_| "publish_index_io")?;
                match std::fs::hard_link(&temp, &path) {
                    Ok(()) => (),
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
                    Err(e) if e.kind() == std::io::ErrorKind::Unsupported => {
                        match opts.open(&path) {
                            Ok(mut final_file) => final_file
                                .write_all(&key)
                                .and_then(|()| final_file.sync_all())
                                .map_err(|_| "publish_index_io")?,
                            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
                            Err(_) => return Err("publish_index_io".into()),
                        }
                    }
                    Err(_) => return Err("publish_index_io".into()),
                }
                #[cfg(unix)]
                std::fs::File::open(dir)
                    .and_then(|f| f.sync_all())
                    .map_err(|_| "publish_index_io")?;
                Ok(())
            })();
            key.fill(0);
            let _ = std::fs::remove_file(&temp);
            result?;
        }
        let mut options = std::fs::OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NOFOLLOW);
        }
        let mut file = options.open(path).map_err(|_| "publish_index_io")?;
        let metadata = file.metadata().map_err(|_| "publish_index_io")?;
        if !metadata.is_file() || metadata.len() != 32 {
            return Err("publish_replay_key_corrupt".into());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if metadata.permissions().mode() & 0o077 != 0 {
                return Err("publish_index_io".into());
            }
        }
        let mut key = [0u8; 32];
        file.read_exact(&mut key).map_err(|_| "publish_index_io")?;
        let result = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, &key);
        key.fill(0);
        Ok(result)
    }
    pub fn passcode_fingerprint(&self, passcode: &str) -> String {
        ring::hmac::sign(&self.replay_key, passcode.as_bytes())
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect()
    }
    pub fn reserve(
        &self,
        account: &str,
        destination: &str,
        approval: &str,
        owner_session_id: &str,
        summary: &PublishedAppSummary,
    ) -> Result<(), String> {
        self.reserve_for_request(
            account,
            destination,
            approval,
            owner_session_id,
            summary,
            None,
        )
    }
    pub fn reserve_for_request(
        &self,
        account: &str,
        destination: &str,
        approval: &str,
        owner_session_id: &str,
        summary: &PublishedAppSummary,
        request: Option<&str>,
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
            "INSERT INTO snapshots (snapshot_id,approval_id,account_id,owner_session_id,state,bytes,summary_json,destination) VALUES (?1,?2,?3,?4,'pending',?5,?6,?7)",
            params![
                summary.snapshot_id.as_str(),
                approval,
                account,
                owner_session_id,
                i64::try_from(summary.published_bytes).map_err(|_| "invalid_request")?,
                json,
                destination
            ],
        )
        .map_err(|_| "invalid_request")?;
        if let Some(request) = request
            && tx.execute("UPDATE publish_requests SET snapshot_id=?2 WHERE client_request_id=?1 AND frame_kind='publish' AND state='in_flight' AND snapshot_id IS NULL", params![request,summary.snapshot_id.as_str()]).map_err(|_| "publish_index_io")? != 1 {
            return Err("invalid_request".into());
        }
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn matches_destination(
        &self,
        snapshot: &str,
        account: &str,
        destination: &str,
    ) -> Result<bool, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        c.query_row("SELECT EXISTS(SELECT 1 FROM snapshots WHERE snapshot_id=?1 AND account_id=?2 AND destination=?3)", params![snapshot,account,destination], |r| r.get(0)).map_err(|_| "publish_index_io".into())
    }
    pub fn require_cleanup(&self, snapshot: &str) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        if c.execute(
            "UPDATE snapshots SET cleanup_required=1 WHERE snapshot_id=?1 AND state='pending'",
            [snapshot],
        )
        .map_err(|_| "publish_index_io")?
            != 1
        {
            return Err("invalid_transition".into());
        }
        Ok(())
    }
    pub fn needs_cleanup(&self, snapshot: &str) -> Result<bool, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        c.query_row(
            "SELECT cleanup_required FROM snapshots WHERE snapshot_id=?1",
            [snapshot],
            |r| r.get(0),
        )
        .map_err(|_| "publish_index_io".into())
    }
    pub fn clear_cleanup(&self, snapshot: &str) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        c.execute(
            "UPDATE snapshots SET cleanup_required=0 WHERE snapshot_id=?1 AND state='revoked'",
            [snapshot],
        )
        .map_err(|_| "publish_index_io")?;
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
    pub fn visibility_intent(
        &self,
        snapshot: &str,
        request: &str,
        visibility: goat2_contracts::ArtifactPublishVisibility,
        passcode: bool,
    ) -> Result<i64, String> {
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let existing: Option<(String, i64, bool)> = tx
            .query_row(
                "SELECT request_id,seq,needs_passcode FROM visibility_intents WHERE snapshot_id=?1",
                [snapshot],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
            .map_err(|_| "publish_index_io")?;
        if let Some((owner, seq, needs_passcode)) = existing {
            if needs_passcode {
                tx.execute(
                    "DELETE FROM visibility_intents WHERE snapshot_id=?1",
                    [snapshot],
                )
                .map_err(|_| "publish_index_io")?;
            } else {
                return if owner == request {
                    Ok(seq)
                } else {
                    Err("request_in_flight".into())
                };
            }
        }
        let seq: i64 = tx.query_row("UPDATE snapshots SET visibility_seq=visibility_seq+1 WHERE snapshot_id=?1 AND state='active' RETURNING visibility_seq", [snapshot], |r| r.get(0)).map_err(|_| "publish_index_io")?;
        tx.execute("INSERT INTO visibility_intents(snapshot_id,request_id,target_json,passcode_supplied,seq) VALUES (?1,?2,?3,?4,?5)", params![snapshot,request,serde_json::to_string(&visibility).map_err(|_| "publish_index_io")?,passcode,seq]).map_err(|_| "publish_index_io")?;
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(seq)
    }
    pub fn visibility_barrier_seq(&self, snapshot: &str, seq: i64) -> Result<i64, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        c.query_row("UPDATE snapshots SET visibility_seq=MAX(visibility_seq,?2)+1 WHERE snapshot_id=?1 AND state='active' RETURNING visibility_seq", params![snapshot,seq], |r| r.get(0)).map_err(|_| "publish_index_io".into())
    }
    pub fn observe_visibility_seq(&self, snapshot: &str, seq: i64) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        if c.execute("UPDATE snapshots SET visibility_seq=MAX(visibility_seq,?2) WHERE snapshot_id=?1 AND state='active'", params![snapshot,seq]).map_err(|_| "publish_index_io")? != 1 {
            return Err("invalid_transition".into());
        }
        Ok(())
    }
    pub fn visibility_intents(&self) -> Result<Vec<VisibilityIntent>, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let mut stmt = c.prepare("SELECT snapshot_id,request_id,target_json,passcode_supplied,seq FROM visibility_intents WHERE needs_passcode=0").map_err(|_| "publish_index_io")?;
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, bool>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            })
            .map_err(|_| "publish_index_io")?;
        rows.map(|row| {
            let (s, r, v, p, seq) = row.map_err(|_| "publish_index_io")?;
            Ok((
                s,
                r,
                serde_json::from_str(&v).map_err(|_| "publish_index_corrupt")?,
                p,
                seq,
            ))
        })
        .collect()
    }
    pub fn visibility_needs_passcode(&self, request: &str) -> Result<(), String> {
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        tx.execute(
            "UPDATE visibility_intents SET needs_passcode=1 WHERE request_id=?1",
            [request],
        )
        .map_err(|_| "publish_index_io")?;
        let reply = serde_json::to_string(&Result::<PublishedAppSummary, String>::Err(
            "needs_passcode".into(),
        ))
        .map_err(|_| "publish_index_io")?;
        tx.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE client_request_id=?1 AND state='in_flight'", params![request,reply]).map_err(|_| "publish_index_io")?;
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn begin_revocation(
        &self,
        summary: &PublishedAppSummary,
        request: Option<&str>,
    ) -> Result<(), String> {
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        if let Some(request) = request
            && tx.execute("UPDATE publish_requests SET snapshot_id=?2 WHERE client_request_id=?1 AND frame_kind='unpublish' AND state='in_flight' AND snapshot_id IS NULL", params![request,summary.snapshot_id.as_str()]).map_err(|_| "publish_index_io")? != 1 {
            return Err("invalid_request".into());
        }
        let reply = serde_json::to_string(&Result::<PublishedAppSummary, String>::Err(
            "revoked".into(),
        ))
        .map_err(|_| "publish_index_io")?;
        tx.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE state='in_flight' AND client_request_id IN (SELECT request_id FROM visibility_intents WHERE snapshot_id=?1)", params![summary.snapshot_id.as_str(), reply]).map_err(|_| "publish_index_io")?;
        tx.execute(
            "DELETE FROM visibility_intents WHERE snapshot_id=?1",
            [summary.snapshot_id.as_str()],
        )
        .map_err(|_| "publish_index_io")?;
        if summary.state == PublishedSnapshotState::Active {
            let mut revoking = summary.clone();
            revoking.state = PublishedSnapshotState::Revoking;
            if tx.execute("UPDATE snapshots SET state='revoking', summary_json=?2 WHERE snapshot_id=?1 AND state='active'", params![summary.snapshot_id.as_str(), serde_json::to_string(&revoking).map_err(|_| "publish_index_io")?]).map_err(|_| "publish_index_io")? != 1 { return Err("invalid_transition".into()); }
        }
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn complete_visibility(
        &self,
        summary: &PublishedAppSummary,
        request: &str,
    ) -> Result<(), String> {
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let json = serde_json::to_string(summary).map_err(|_| "publish_index_io")?;
        let reply = serde_json::to_string(&Result::<_, String>::Ok(summary))
            .map_err(|_| "publish_index_io")?;
        if tx
            .execute(
                "UPDATE snapshots SET summary_json=?2 WHERE snapshot_id=?1 AND state='active'",
                params![summary.snapshot_id.as_str(), json],
            )
            .map_err(|_| "publish_index_io")?
            != 1
        {
            return Err("invalid_transition".into());
        }
        if tx.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE client_request_id=?1 AND state='in_flight'",params![request,reply]).map_err(|_| "publish_index_io")? != 1 { return Err("invalid_request".into()); }
        tx.execute(
            "DELETE FROM visibility_intents WHERE request_id=?1",
            [request],
        )
        .map_err(|_| "publish_index_io")?;
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn fail_visibility(
        &self,
        summary: &PublishedAppSummary,
        request: &str,
        error: &str,
    ) -> Result<(), String> {
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let json = serde_json::to_string(summary).map_err(|_| "publish_index_io")?;
        let reply =
            serde_json::to_string(&Result::<PublishedAppSummary, String>::Err(error.into()))
                .map_err(|_| "publish_index_io")?;
        if tx
            .execute(
                "UPDATE snapshots SET summary_json=?2 WHERE snapshot_id=?1 AND state='active'",
                params![summary.snapshot_id.as_str(), json],
            )
            .map_err(|_| "publish_index_io")?
            != 1
        {
            return Err("invalid_transition".into());
        }
        if tx.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE client_request_id=?1 AND state='in_flight'", params![request, reply]).map_err(|_| "publish_index_io")? != 1 { return Err("invalid_request".into()); }
        tx.execute(
            "DELETE FROM visibility_intents WHERE request_id=?1",
            [request],
        )
        .map_err(|_| "publish_index_io")?;
        tx.commit().map_err(|_| "publish_index_io")?;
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
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let state = |s| match s {
            PublishedSnapshotState::Pending => "pending",
            PublishedSnapshotState::Active => "active",
            PublishedSnapshotState::Revoking => "revoking",
            PublishedSnapshotState::Revoked => "revoked",
        };
        let n = tx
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
        let kind = match summary.state {
            PublishedSnapshotState::Active => Some("publish"),
            PublishedSnapshotState::Revoked => Some("unpublish"),
            _ => None,
        };
        if let Some(kind) = kind {
            let reply = serde_json::to_string(&Result::<_, String>::Ok(summary))
                .map_err(|_| "publish_index_io")?;
            tx.execute("UPDATE publish_requests SET state='done',reply_json=?3 WHERE snapshot_id=?1 AND frame_kind=?2 AND state='in_flight'", params![summary.snapshot_id.as_str(),kind,reply]).map_err(|_| "publish_index_io")?;
        }
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    /// Reserve a request ID atomically; returns its saved reply, or None while in flight.
    pub fn begin_request(&self, id: &str, kind: &str, hash: &str) -> Result<RequestState, String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let inserted = c
            .execute(
                "INSERT OR IGNORE INTO publish_requests (client_request_id,frame_kind,args_sha256,state,reply_json) VALUES (?1,?2,?3,'in_flight',NULL)",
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
    pub fn interrupt_requests(&self, account: &str, destination: &str) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let reply = serde_json::to_string(&Result::<PublishedAppSummary, String>::Err(
            "publish_interrupted".into(),
        ))
        .map_err(|_| "publish_index_io")?;
        c.execute(
            "UPDATE publish_requests SET state='done', reply_json=?1 WHERE state='in_flight' AND client_request_id NOT IN (SELECT request_id FROM visibility_intents) AND (snapshot_id IS NULL OR snapshot_id IN (SELECT snapshot_id FROM snapshots WHERE account_id=?2 AND destination=?3))",
            params![reply,account,destination],
        )
        .map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn reconcile_terminal_requests(
        &self,
        account: &str,
        destination: &str,
    ) -> Result<(), String> {
        let mut c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = c
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| "publish_index_io")?;
        let rows: Vec<(String, String)> = {
            let mut stmt = tx.prepare("SELECT r.client_request_id,s.summary_json FROM publish_requests r JOIN snapshots s ON s.snapshot_id=r.snapshot_id WHERE r.state='in_flight' AND s.account_id=?1 AND s.destination=?2 AND ((r.frame_kind='publish' AND s.state='active') OR (r.frame_kind='unpublish' AND s.state='revoked'))").map_err(|_| "publish_index_io")?;
            let rows = stmt
                .query_map(params![account, destination], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .map_err(|_| "publish_index_io")?;
            rows.collect::<Result<_, _>>()
                .map_err(|_| "publish_index_io")?
        };
        for (id, json) in rows {
            let summary: PublishedAppSummary =
                serde_json::from_str(&json).map_err(|_| "publish_index_corrupt")?;
            let reply = serde_json::to_string(&Result::<_, String>::Ok(summary))
                .map_err(|_| "publish_index_io")?;
            tx.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE client_request_id=?1 AND state='in_flight'", params![id,reply]).map_err(|_| "publish_index_io")?;
        }
        tx.commit().map_err(|_| "publish_index_io")?;
        Ok(())
    }
    pub fn finish_request(&self, id: &str, reply: &str) -> Result<(), String> {
        let c = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        if c.execute("UPDATE publish_requests SET state='done',reply_json=?2 WHERE client_request_id=?1 AND state='in_flight'", params![id,reply]).map_err(|_| "publish_index_io")? != 1 {
            let same: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM publish_requests WHERE client_request_id=?1 AND state='done' AND reply_json=?2)", params![id,reply], |r| r.get(0)).map_err(|_| "publish_index_io")?;
            if !same { return Err("invalid_request".into()); }
        }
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
    #[test]
    fn replay_key_is_stable_and_restricts_access() {
        let dir = tempfile::tempdir().unwrap();
        let index = PublishIndex::open(dir.path()).unwrap();
        let fingerprint = index.passcode_fingerprint("first-passcode");
        assert_ne!(fingerprint, index.passcode_fingerprint("other-passcode"));
        drop(index);
        let reopened = PublishIndex::open(dir.path()).unwrap();
        assert_eq!(fingerprint, reopened.passcode_fingerprint("first-passcode"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let metadata =
                std::fs::metadata(dir.path().join("artifacts/publish-replay.key")).unwrap();
            assert_eq!(metadata.permissions().mode() & 0o777, 0o600);
        }
    }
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
    fn visibility_sequence_survives_restart_and_barriers_consume_numbers() {
        let dir = tempfile::tempdir().unwrap();
        let index = PublishIndex::open(dir.path()).unwrap();
        let mut summary = row();
        index
            .reserve(
                "a",
                "https://example.invalid",
                "approval",
                "session",
                &summary,
            )
            .unwrap();
        summary.state = PublishedSnapshotState::Active;
        index
            .transition(&summary, PublishedSnapshotState::Pending)
            .unwrap();
        let id = summary.snapshot_id.as_str();
        index.begin_request("one", "visibility", "hash").unwrap();
        assert_eq!(
            index
                .visibility_intent(id, "one", ArtifactPublishVisibility::AnyoneWithLink, false)
                .unwrap(),
            1
        );
        drop(index);
        let index = PublishIndex::open(dir.path()).unwrap();
        assert_eq!(index.visibility_intents().unwrap()[0].4, 1);
        assert_eq!(index.visibility_barrier_seq(id, 1).unwrap(), 2);
        index
            .fail_visibility(&summary, "one", "visibility_failed")
            .unwrap();
        index.begin_request("two", "visibility", "hash").unwrap();
        assert_eq!(
            index
                .visibility_intent(id, "two", ArtifactPublishVisibility::AnyoneWithLink, false)
                .unwrap(),
            3
        );
    }
    #[test]
    fn upgrades_legacy_snapshot_index_with_cleanup_marker() {
        let dir = tempfile::tempdir().unwrap();
        let artifacts = dir.path().join("artifacts");
        std::fs::create_dir(&artifacts).unwrap();
        let conn = Connection::open(artifacts.join("published-index.sqlite")).unwrap();
        conn.execute_batch("CREATE TABLE snapshots (snapshot_id TEXT PRIMARY KEY, approval_id TEXT UNIQUE NOT NULL, account_id TEXT NOT NULL, owner_session_id TEXT NOT NULL, state TEXT NOT NULL, bytes INTEGER NOT NULL, summary_json TEXT NOT NULL);").unwrap();
        let legacy = row();
        conn.execute(
            "INSERT INTO snapshots VALUES (?1,'legacy','account','session','pending',10,?2)",
            params![
                legacy.snapshot_id.as_str(),
                serde_json::to_string(&legacy).unwrap()
            ],
        )
        .unwrap();
        drop(conn);
        let index = PublishIndex::open(dir.path()).unwrap();
        let seq: i64 = index
            .conn
            .lock()
            .unwrap()
            .query_row(
                "SELECT visibility_seq FROM snapshots WHERE snapshot_id=?1",
                [legacy.snapshot_id.as_str()],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(seq, 0);
        assert!(
            !index
                .matches_destination(
                    legacy.snapshot_id.as_str(),
                    "account",
                    "https://example.invalid"
                )
                .unwrap()
        );
        let mut s = row();
        s.snapshot_id = PublishedSnapshotId::new("pub_22222222222222222222222222222222");
        index
            .reserve(
                "account",
                "https://example.invalid",
                "approval",
                "session",
                &s,
            )
            .unwrap();
        assert!(!index.needs_cleanup(s.snapshot_id.as_str()).unwrap());
        index.require_cleanup(s.snapshot_id.as_str()).unwrap();
        drop(index);
        assert!(
            PublishIndex::open(dir.path())
                .unwrap()
                .needs_cleanup(s.snapshot_id.as_str())
                .unwrap()
        );
    }
    #[test]
    fn interrupted_replay_key_creation_recovers_without_rows() {
        let dir = tempfile::tempdir().unwrap();
        let artifacts = dir.path().join("artifacts");
        std::fs::create_dir_all(&artifacts).unwrap();
        std::fs::write(artifacts.join("publish-replay.key.partial"), b"partial").unwrap();
        std::fs::write(artifacts.join("publish-replay.key"), b"partial").unwrap();
        let index = PublishIndex::open(dir.path()).unwrap();
        let fingerprint = index.passcode_fingerprint("secret");
        drop(index);
        assert_eq!(
            PublishIndex::open(dir.path())
                .unwrap()
                .passcode_fingerprint("secret"),
            fingerprint
        );
    }
    #[test]
    fn replay_key_preserved_and_corrupt_key_with_rows_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let index = PublishIndex::open(dir.path()).unwrap();
        let before = index.passcode_fingerprint("secret");
        index
            .reserve(
                "a",
                "https://example.invalid",
                "approval",
                "session",
                &row(),
            )
            .unwrap();
        drop(index);
        assert_eq!(
            PublishIndex::open(dir.path())
                .unwrap()
                .passcode_fingerprint("secret"),
            before
        );
        std::fs::write(dir.path().join("artifacts/publish-replay.key"), b"partial").unwrap();
        assert!(
            matches!(PublishIndex::open(dir.path()), Err(error) if error == "publish_replay_key_corrupt")
        );
    }
    #[test]
    fn quota_state_machine_and_request_replay_are_durable() {
        let dir = tempfile::tempdir().unwrap();
        let index = PublishIndex::open(dir.path()).unwrap();
        let mut s = row();
        index
            .reserve("a", "https://example.invalid", "approval", "session", &s)
            .unwrap();
        assert_eq!(index.quota("a").unwrap().apps, 1);
        assert!(
            index
                .reserve("a", "https://example.invalid", "approval", "session", &s)
                .is_err()
        );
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
