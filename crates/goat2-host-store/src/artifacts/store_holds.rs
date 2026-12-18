//! Durable, replay-safe holds for published artifact versions.
use super::*;

impl ArtifactStore {
    /// Acquire a hold exactly once. A previously released key can never be acquired again.
    pub fn increment_hold(
        &self,
        artifact_id: &ArtifactId,
        version_id: &ArtifactVersionId,
        hold_key: &str,
    ) -> Result<bool, ArtifactStoreError> {
        self.change_hold(artifact_id, version_id, hold_key, hold_key, true)
    }

    /// Release a hold exactly once, including when acquisition has not yet happened.
    pub fn release_hold(
        &self,
        artifact_id: &ArtifactId,
        version_id: &ArtifactVersionId,
        release_key: &str,
        hold_key: &str,
    ) -> Result<bool, ArtifactStoreError> {
        self.change_hold(artifact_id, version_id, release_key, hold_key, false)
    }

    fn change_hold(
        &self,
        artifact_id: &ArtifactId,
        version_id: &ArtifactVersionId,
        key: &str,
        hold_key: &str,
        acquire: bool,
    ) -> Result<bool, ArtifactStoreError> {
        if key.is_empty() || hold_key.is_empty() || (!acquire && key == hold_key) {
            return Err(err(Code::InvalidRequest, "invalid hold key"));
        }
        let mut conn = self.writer();
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(sql)?;
        let previous: Option<(String, String, String, i64)> = tx.query_row(
            "SELECT artifact_id, version_id, hold_key, delta FROM artifact_hold_journal WHERE journal_key = ?1",
            [key], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        ).optional().map_err(sql)?;
        let released: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM artifact_hold_journal WHERE hold_key = ?1 AND delta <= 0)", [hold_key], |r| r.get(0)).map_err(sql)?;
        if acquire && released {
            return Err(err(Code::InvalidRequest, "hold already released"));
        }
        if let Some((aid, vid, original, delta)) = previous {
            if aid != artifact_id.as_str()
                || vid != version_id.as_str()
                || original != hold_key
                || (acquire != (delta == 1))
            {
                return Err(err(Code::InvalidRequest, "hold journal key reused"));
            }
            return Ok(true);
        }
        if !acquire && released {
            return Err(err(Code::InvalidRequest, "hold already released"));
        }
        let delta = if acquire {
            1
        } else {
            let held: Option<(String, String, i64)> = tx.query_row(
                "SELECT artifact_id, version_id, delta FROM artifact_hold_journal WHERE journal_key = ?1", [hold_key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            ).optional().map_err(sql)?;
            match held {
                Some((a, v, 1)) if a == artifact_id.as_str() && v == version_id.as_str() => -1,
                Some(_) => {
                    return Err(err(Code::InvalidRequest, "hold key does not match version"));
                }
                None => 0,
            }
        };
        tx.execute("INSERT INTO artifact_hold_journal (journal_key, artifact_id, version_id, hold_key, delta, applied_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6)", params![key, artifact_id.as_str(), version_id.as_str(), hold_key, delta, to_i64(self.now())]).map_err(sql)?;
        self.fail(FailPoint::HoldBeforeCount)
            .map_err(ArtifactStoreError::from)?;
        if delta != 0 {
            let changed = tx.execute("UPDATE artifact_versions SET hold_count = hold_count + ?3 WHERE artifact_id = ?1 AND version_id = ?2 AND hold_count + ?3 >= 0", params![artifact_id.as_str(), version_id.as_str(), delta]).map_err(sql)?;
            if changed != 1 {
                return Err(err(
                    Code::InvalidRequest,
                    "artifact version missing or invalid hold count",
                ));
            }
        }
        tx.commit().map_err(sql)?;
        Ok(false)
    }
}
