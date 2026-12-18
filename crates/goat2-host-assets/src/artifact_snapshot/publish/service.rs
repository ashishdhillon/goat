//! Serialized publication transitions with crash-safe holds and remote fencing.
use super::super::sha256_hex;
use super::{
    challenge::ChallengeBook,
    index::{PublishIndex, RequestState},
    manifest::{ExternalPublishedManifest, canonical_sha256, scan_fields},
    transport::{PublishTransport, UploadRequest},
};
use goat2_contracts::{
    ArtifactId, ArtifactPublishReviewChallenge, ArtifactPublishVisibility, ArtifactVersionId,
    PublishedAppOpenResult, PublishedAppSummary, PublishedAppsResult, PublishedSnapshotState,
};
use goat2_host_store::artifacts::ArtifactStore;
use std::collections::HashSet;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use tokio::sync::{Mutex, Notify};

pub trait HoldStore: Send + Sync {
    fn read_for_publish(
        &self,
        _artifact: &ArtifactId,
        _version: u32,
    ) -> Result<goat2_host_store::artifacts::ArtifactContent, String> {
        Err("publish_unavailable".into())
    }
    fn increment(
        &self,
        artifact: &ArtifactId,
        version: &ArtifactVersionId,
        hold: &str,
    ) -> Result<(), String>;
    fn release(
        &self,
        artifact: &ArtifactId,
        version: &ArtifactVersionId,
        release: &str,
        hold: &str,
    ) -> Result<(), String>;
}
impl HoldStore for ArtifactStore {
    fn read_for_publish(
        &self,
        artifact: &ArtifactId,
        version: u32,
    ) -> Result<goat2_host_store::artifacts::ArtifactContent, String> {
        self.read(artifact, Some(version))
            .map_err(|_| "artifact_unavailable".into())
    }
    fn increment(&self, a: &ArtifactId, v: &ArtifactVersionId, h: &str) -> Result<(), String> {
        self.increment_hold(a, v, h)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
    fn release(
        &self,
        a: &ArtifactId,
        v: &ArtifactVersionId,
        r: &str,
        h: &str,
    ) -> Result<(), String> {
        self.release_hold(a, v, r, h)
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
}

pub struct PublishService {
    pub index: Arc<PublishIndex>,
    pub challenges: ChallengeBook,
    holds: Arc<dyn HoldStore>,
    transport: Arc<dyn PublishTransport>,
    gate: Mutex<()>,
    changed: Notify,
    recovered: AtomicBool,
    pub configured: bool,
    pub destination: String,
    pub account_id: String,
    in_flight: std::sync::Mutex<HashSet<String>>,
    mismatch_logged: AtomicBool,
    #[cfg(test)]
    crash_at: std::sync::atomic::AtomicU8,
}
struct UploadGuard<'a> {
    active: &'a std::sync::Mutex<HashSet<String>>,
    id: String,
}
impl Drop for UploadGuard<'_> {
    fn drop(&mut self) {
        self.active
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.id);
    }
}
impl PublishService {
    pub fn new(
        index: Arc<PublishIndex>,
        holds: Arc<dyn HoldStore>,
        transport: Arc<dyn PublishTransport>,
        configured: bool,
        destination: String,
    ) -> Self {
        Self {
            index,
            challenges: ChallengeBook::default(),
            holds,
            transport,
            gate: Mutex::new(()),
            changed: Notify::new(),
            recovered: AtomicBool::new(false),
            configured,
            destination,
            account_id: String::new(),
            in_flight: std::sync::Mutex::new(HashSet::new()),
            mismatch_logged: AtomicBool::new(false),
            #[cfg(test)]
            crash_at: std::sync::atomic::AtomicU8::new(0),
        }
    }
    #[cfg(test)]
    fn inject_crash(&self, point: u8) {
        if self.crash_at.load(Ordering::Relaxed) == point {
            panic!("injected interruption at {point}");
        }
    }
    pub fn with_account_id(mut self, account_id: String) -> Self {
        self.account_id = account_id;
        self
    }
    pub fn read_for_publish(
        &self,
        artifact: &ArtifactId,
        version: u32,
    ) -> Result<goat2_host_store::artifacts::ArtifactContent, String> {
        self.holds.read_for_publish(artifact, version)
    }
    pub fn is_recovered(&self) -> bool {
        self.recovered.load(Ordering::Acquire)
    }
    fn keys(s: &PublishedAppSummary) -> (String, String) {
        (
            format!("pub:{}:hold", s.snapshot_id.as_str()),
            format!("pub:{}:release", s.snapshot_id.as_str()),
        )
    }
    fn release(&self, s: &PublishedAppSummary) -> Result<(), String> {
        let (h, r) = Self::keys(s);
        self.holds.release(&s.artifact_id, &s.version_id, &r, &h)
    }
    fn matches_transport(&self, s: &PublishedAppSummary) -> Result<bool, String> {
        let matches = !self.account_id.is_empty()
            && !self.destination.is_empty()
            && self.index.matches_destination(
                s.snapshot_id.as_str(),
                &self.account_id,
                &self.destination,
            )?;
        if !matches && !self.mismatch_logged.swap(true, Ordering::Relaxed) {
            tracing::warn!("publish row does not match the current destination or account");
        }
        Ok(matches)
    }
    fn require_bound(&self, account: &str, snapshot: &str) -> Result<(), String> {
        let s = self
            .index
            .list(account)?
            .into_iter()
            .find(|s| s.snapshot_id.as_str() == snapshot)
            .ok_or("not_found")?;
        if self.matches_transport(&s)? {
            Ok(())
        } else {
            Err("publish_unavailable".into())
        }
    }
    async fn revoke_locked(&self, s: PublishedAppSummary) -> Result<PublishedAppSummary, String> {
        self.revoke_locked_for_request(s, None).await
    }
    async fn revoke_locked_for_request(
        &self,
        mut s: PublishedAppSummary,
        request: Option<&str>,
    ) -> Result<PublishedAppSummary, String> {
        self.index.begin_revocation(&s, request)?;
        match s.state {
            PublishedSnapshotState::Pending => {
                self.transport.fence_revoked(s.snapshot_id.as_str()).await?;
                self.release(&s)?;
                s.state = PublishedSnapshotState::Revoked;
                self.index.transition(&s, PublishedSnapshotState::Pending)?;
            }
            PublishedSnapshotState::Active => {
                s.state = PublishedSnapshotState::Revoking;
                self.transport.delete(s.snapshot_id.as_str()).await?;
                #[cfg(test)]
                self.inject_crash(3);
                self.release(&s)?;
                s.state = PublishedSnapshotState::Revoked;
                self.index
                    .transition(&s, PublishedSnapshotState::Revoking)?;
                #[cfg(test)]
                self.inject_crash(4);
            }
            PublishedSnapshotState::Revoking => {
                self.transport.delete(s.snapshot_id.as_str()).await?;
                self.release(&s)?;
                s.state = PublishedSnapshotState::Revoked;
                self.index
                    .transition(&s, PublishedSnapshotState::Revoking)?;
            }
            PublishedSnapshotState::Revoked => {
                self.release(&s)?;
            }
        }
        self.index.clear_cleanup(s.snapshot_id.as_str())?;
        Ok(s)
    }
    /// Scan an exact source version and mint the approval for its redacted external manifest.
    #[allow(clippy::too_many_arguments)] // -- the owner review binds each challenge field explicitly
    pub fn review(
        &self,
        session: &str,
        account: &str,
        artifact: &goat2_contracts::ArtifactRecord,
        version: &goat2_contracts::ArtifactVersionRecord,
        body: &str,
        metadata: &std::collections::BTreeMap<String, String>,
        visibility: ArtifactPublishVisibility,
        expires_at_ms: u64,
        now: u64,
    ) -> Result<
        (
            ArtifactPublishReviewChallenge,
            ExternalPublishedManifest,
            String,
        ),
        String,
    > {
        if !self.configured || !self.is_recovered() {
            return Err("publish_unavailable".into());
        }
        if artifact.artifact_id != version.artifact_id
            || sha256_hex(body.as_bytes()) != version.content_sha256
        {
            return Err("invalid_request".into());
        }
        let scanned = scan_fields(body, &artifact.title, metadata);
        let bytes = scanned.body.len() as u64;
        let manifest = ExternalPublishedManifest {
            snapshot_id: goat2_contracts::PublishedSnapshotId::new(format!(
                "pub_{}",
                super::super::random_hex_128().map_err(|_| "randomness_unavailable")?
            )),
            artifact_id: artifact.artifact_id.clone(),
            version: version.version,
            kind: artifact.kind.clone(),
            title: scanned.title,
            metadata: scanned.metadata,
            published_sha256: sha256_hex(scanned.body.as_bytes()),
            bytes,
            visibility,
            created_at_ms: now,
            expires_at_ms,
        };
        let secret_findings_present = scanned
            .findings
            .iter()
            .any(|f| f.kind == goat2_contracts::PublishFindingKind::Secret);
        let mut local_path_preview = Vec::new();
        if scanned
            .findings
            .iter()
            .any(|f| f.kind == goat2_contracts::PublishFindingKind::LocalPath)
        {
            for value in std::iter::once(&scanned.body)
                .chain(std::iter::once(&manifest.title))
                .chain(manifest.metadata.values())
            {
                for word in value.split_whitespace() {
                    if let Some(offset) = word.find('~') {
                        let suffix = &word[offset..];
                        if !matches!(
                            suffix.chars().nth(1),
                            None | Some('/')
                                | Some('\\')
                                | Some('"')
                                | Some('\'')
                                | Some('<')
                                | Some('>')
                                | Some('`')
                        ) {
                            continue;
                        }
                        let preview: String = suffix
                            .trim_end_matches(['"', '\'', '<', '>', '`'])
                            .chars()
                            .take(256)
                            .collect();
                        if !local_path_preview.contains(&preview) && local_path_preview.len() < 16 {
                            local_path_preview.push(preview);
                        }
                    }
                }
            }
        }
        let challenge = ArtifactPublishReviewChallenge {
            approval_id: String::new(),
            owner_session_id: session.into(),
            account_id: account.into(),
            artifact_id: artifact.artifact_id.clone(),
            version_id: version.version_id.clone(),
            source_sha256: version.content_sha256.clone(),
            published_sha256: manifest.published_sha256.clone(),
            external_manifest_sha256: canonical_sha256(
                &serde_json::to_value(&manifest).map_err(|_| "invalid_request")?,
            )
            .map_err(|_| "invalid_request")?,
            visibility,
            expires_at_ms,
            upload_destination: self.destination.clone(),
            challenge_sha256: String::new(),
            findings: scanned.findings,
            secret_findings_present,
            local_path_preview,
            published_bytes: bytes,
            quota: self.index.quota(account)?,
        };
        let challenge = self
            .challenges
            .issue(challenge, &artifact.capabilities, now)
            .map_err(str::to_owned)?;
        self.challenges
            .attach_payload(
                &challenge.approval_id,
                manifest.clone(),
                scanned.body.clone(),
            )
            .map_err(str::to_owned)?;
        Ok((challenge, manifest, scanned.body))
    }
    #[allow(clippy::too_many_arguments)] // -- publish takes the redeemed challenge fields one by one
    pub async fn publish(
        &self,
        request_id: &str,
        session: &str,
        approval: &str,
        challenge_hash: &str,
        passcode: Option<String>,
        publish_redacted_copy: bool,
        approve_local_paths: bool,
        now: u64,
    ) -> Result<PublishedAppSummary, String> {
        if !self.configured || !self.is_recovered() {
            return Err("publish_unavailable".into());
        }
        if request_id.is_empty() {
            return Err("invalid_request".into());
        }
        let args = canonical_sha256(&serde_json::json!({"approval":approval,"challenge":challenge_hash,"passcodeSha256":passcode.as_ref().map(|s| sha256_hex(s.as_bytes())),"redacted":publish_redacted_copy,"paths":approve_local_paths})).map_err(|_| "invalid_request")?;
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        loop {
            let notified = self.changed.notified();
            let guard = self.gate.lock().await;
            match self.index.begin_request(request_id, "publish", &args)? {
                RequestState::Done(reply) => {
                    return serde_json::from_str(&reply)
                        .map_err(|_| "publish_index_corrupt".to_owned())?;
                }
                RequestState::InFlight => {
                    drop(guard);
                    tokio::select! {
                        _ = notified => {},
                        _ = tokio::time::sleep_until(deadline) => return Err("request_in_flight".into()),
                        _ = tokio::time::sleep(std::time::Duration::from_millis(25)) => {},
                    }
                }
                RequestState::New => {
                    let prior = self.index.by_approval(approval, session);
                    let result = match prior {
                        Ok(Some(existing)) => Ok(existing),
                        Err(err) => Err(err),
                        Ok(None) => {
                            match self.challenges.payload(approval).map_err(str::to_owned) {
                                Ok((manifest, body)) => {
                                    self.publish_started(
                                        guard,
                                        request_id,
                                        session,
                                        approval,
                                        challenge_hash,
                                        manifest,
                                        body,
                                        passcode,
                                        publish_redacted_copy,
                                        approve_local_paths,
                                        now,
                                    )
                                    .await
                                }
                                Err(err) => Err(err),
                            }
                        }
                    };
                    let encoded = serde_json::to_string(&result).map_err(|_| "publish_index_io")?;
                    self.index.finish_request(request_id, &encoded)?;
                    self.changed.notify_waiters();
                    return result;
                }
            }
        }
    }
    #[allow(clippy::too_many_arguments)] // -- the started publish carries the same challenge fields
    async fn publish_started(
        &self,
        guard: tokio::sync::MutexGuard<'_, ()>,
        request_id: &str,
        session: &str,
        approval: &str,
        challenge_hash: &str,
        manifest: ExternalPublishedManifest,
        body: String,
        passcode: Option<String>,
        redacted: bool,
        paths: bool,
        now: u64,
    ) -> Result<PublishedAppSummary, String> {
        if let Some(existing) = self.index.by_approval(approval, session)? {
            return Ok(existing);
        }
        if manifest.expires_at_ms <= now {
            return Err("invalid_expiry".into());
        }
        let reviewed: ArtifactPublishReviewChallenge = self
            .challenges
            .redeem(approval, session, challenge_hash, now, redacted, paths)
            .map_err(str::to_owned)?;
        check_passcode(manifest.visibility, passcode.as_deref())?;
        let fields = scan_fields(&body, &manifest.title, &manifest.metadata);
        let manifest_hash =
            canonical_sha256(&serde_json::to_value(&manifest).map_err(|_| "invalid_request")?)
                .map_err(|_| "invalid_request")?;
        if reviewed.artifact_id != manifest.artifact_id
            || reviewed.visibility != manifest.visibility
            || reviewed.expires_at_ms != manifest.expires_at_ms
            || reviewed.upload_destination != self.destination
            || reviewed.external_manifest_sha256 != manifest_hash
            || reviewed.published_sha256 != manifest.published_sha256
            || reviewed.published_bytes != manifest.bytes
            || sha256_hex(body.as_bytes()) != manifest.published_sha256
            || body.len() as u64 != manifest.bytes
            || fields.body != body
            || fields.title != manifest.title
            || fields.metadata != manifest.metadata
        {
            return Err("invalid_request".into());
        }
        let mut summary = PublishedAppSummary {
            snapshot_id: manifest.snapshot_id.clone(),
            artifact_id: manifest.artifact_id.clone(),
            version_id: reviewed.version_id,
            version: manifest.version,
            title: manifest.title.clone(),
            visibility: manifest.visibility,
            state: PublishedSnapshotState::Pending,
            url: None,
            created_at_ms: manifest.created_at_ms,
            expires_at_ms: manifest.expires_at_ms,
            published_bytes: manifest.bytes,
        };
        if reviewed.account_id != self.account_id || self.account_id.is_empty() {
            return Err("publish_unavailable".into());
        }
        self.index.reserve_for_request(
            &reviewed.account_id,
            &self.destination,
            approval,
            session,
            &summary,
            Some(request_id),
        )?;
        let (hold, _) = Self::keys(&summary);
        if let Err(error) = self
            .holds
            .increment(&summary.artifact_id, &summary.version_id, &hold)
        {
            self.index.require_cleanup(summary.snapshot_id.as_str())?;
            self.revoke_locked(summary).await?;
            return Err(error);
        }
        let id = summary.snapshot_id.as_str().to_owned();
        self.in_flight
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id.clone());
        let _upload_guard = UploadGuard {
            active: &self.in_flight,
            id,
        };
        drop(guard);
        let uploaded = self
            .transport
            .put(UploadRequest {
                manifest,
                body: body.into_bytes(),
                passcode,
            })
            .await;
        let _guard = self.gate.lock().await;
        let current = self
            .index
            .by_approval(approval, session)?
            .ok_or("publish_index_corrupt")?;
        if current.state != PublishedSnapshotState::Pending {
            self.transport
                .fence_revoked(current.snapshot_id.as_str())
                .await?;
            self.release(&current)?;
            return Err("publish_revoked".into());
        }
        match uploaded {
            Ok(receipt) => {
                #[cfg(test)]
                self.inject_crash(1);
                summary.state = PublishedSnapshotState::Active;
                summary.url = (summary.visibility != ArtifactPublishVisibility::PrivateOwnerOnly)
                    .then_some(receipt.url);
                self.index
                    .transition(&summary, PublishedSnapshotState::Pending)?;
                #[cfg(test)]
                self.inject_crash(2);
                Ok(summary)
            }
            Err(error) => {
                self.index.require_cleanup(summary.snapshot_id.as_str())?;
                self.revoke_locked(summary).await?;
                Err(error)
            }
        }
    }
    pub async fn recover(&self) -> Result<(), String> {
        let _guard = self.gate.lock().await;
        let mut failure = None;
        if !self.is_recovered() {
            self.index
                .reconcile_terminal_requests(&self.account_id, &self.destination)?;
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| "clock_unavailable")?
            .as_millis()
            .min(u128::from(u64::MAX)) as u64;
        for (_, s) in self.index.all()? {
            if !self.matches_transport(&s)? {
                continue;
            }
            if (s.state != PublishedSnapshotState::Active || s.expires_at_ms <= now)
                && let Err(error) = self.revoke_locked(s).await
            {
                failure.get_or_insert(error);
            }
        }
        self.reconcile_visibility().await?;
        if let Some(error) = failure {
            return Err(error);
        }
        if !self.is_recovered() {
            self.index
                .reconcile_terminal_requests(&self.account_id, &self.destination)?;
            self.index
                .interrupt_requests(&self.account_id, &self.destination)?;
        }
        self.recovered.store(true, Ordering::Release);
        Ok(())
    }
    pub async fn sweep_expired(&self, now: u64) -> Result<(), String> {
        let _guard = self.gate.lock().await;
        let mut failure = None;
        for (_, s) in self.index.all()? {
            if !self.matches_transport(&s)? {
                continue;
            }
            if (s.state == PublishedSnapshotState::Revoking
                || (s.state == PublishedSnapshotState::Active && s.expires_at_ms <= now)
                || (s.state == PublishedSnapshotState::Pending
                    && self.index.needs_cleanup(s.snapshot_id.as_str())?
                    && !self
                        .in_flight
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .contains(s.snapshot_id.as_str()))
                || (s.state == PublishedSnapshotState::Revoked
                    && self.index.needs_cleanup(s.snapshot_id.as_str())?))
                && let Err(error) = self.revoke_locked(s).await
            {
                failure.get_or_insert(error);
            }
        }
        if let Err(error) = self.reconcile_visibility().await {
            failure.get_or_insert(error);
        }
        if let Some(error) = failure {
            return Err(error);
        }
        Ok(())
    }
    pub fn list(&self, account: &str) -> Result<PublishedAppsResult, String> {
        Ok(PublishedAppsResult {
            apps: self
                .index
                .list(account)?
                .into_iter()
                .map(|mut summary| {
                    if summary.visibility == ArtifactPublishVisibility::PrivateOwnerOnly {
                        summary.url = None;
                    }
                    summary
                })
                .collect(),
            quota: self.index.quota(account)?,
            configured: self.configured,
        })
    }
    pub fn status_for_artifact(
        &self,
        artifact: &ArtifactId,
    ) -> Result<Vec<PublishedAppSummary>, String> {
        Ok(self
            .index
            .all()?
            .into_iter()
            .map(|(_, mut s)| {
                if s.visibility == ArtifactPublishVisibility::PrivateOwnerOnly {
                    s.url = None;
                }
                s
            })
            .filter(|s| &s.artifact_id == artifact && s.state != PublishedSnapshotState::Revoked)
            .collect())
    }
    pub fn is_shared(&self, artifact: &ArtifactId) -> Result<bool, String> {
        Ok(self
            .status_for_artifact(artifact)?
            .iter()
            .any(|s| s.state == PublishedSnapshotState::Active))
    }
    pub async fn idempotent<T, F, Fut>(
        &self,
        id: &str,
        kind: &str,
        args: serde_json::Value,
        operation: F,
    ) -> Result<T, String>
    where
        T: serde::Serialize + serde::de::DeserializeOwned,
        F: FnOnce() -> Fut,
        Fut: std::future::Future<Output = Result<T, String>>,
    {
        if id.is_empty() {
            return Err("invalid_request".into());
        }
        let hash = canonical_sha256(&args).map_err(|_| "invalid_request")?;
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        let mut operation = Some(operation);
        loop {
            let notified = self.changed.notified();
            let guard = self.gate.lock().await;
            match self.index.begin_request(id, kind, &hash)? {
                RequestState::Done(reply) => {
                    return serde_json::from_str(&reply)
                        .map_err(|_| "publish_index_corrupt".to_owned())?;
                }
                RequestState::InFlight => {
                    drop(guard);
                    tokio::select! {
                        _ = notified => {},
                        _ = tokio::time::sleep_until(deadline) => return Err("request_in_flight".into()),
                        _ = tokio::time::sleep(std::time::Duration::from_millis(25)) => {},
                    }
                }
                RequestState::New => {
                    drop(guard);
                    let run = operation.take().ok_or("invalid_request")?;
                    let result = run().await;
                    let json = serde_json::to_string(&result).map_err(|_| "publish_index_io")?;
                    self.index.finish_request(id, &json)?;
                    self.changed.notify_waiters();
                    return result;
                }
            }
        }
    }
    pub async fn unpublish_request(
        &self,
        request_id: &str,
        account: &str,
        snapshot: &str,
    ) -> Result<PublishedAppSummary, String> {
        self.require_bound(account, snapshot)?;
        self.idempotent(
            request_id,
            "unpublish",
            serde_json::json!([account, snapshot]),
            || async {
                let _guard = self.gate.lock().await;
                let s = self
                    .index
                    .list(account)?
                    .into_iter()
                    .find(|s| s.snapshot_id.as_str() == snapshot)
                    .ok_or("not_found")?;
                if !self.matches_transport(&s)? {
                    return Err("publish_unavailable".into());
                }
                self.revoke_locked_for_request(s, Some(request_id)).await
            },
        )
        .await
    }
    pub async fn visibility_request(
        &self,
        request_id: &str,
        account: &str,
        snapshot: &str,
        visibility: ArtifactPublishVisibility,
        passcode: Option<String>,
    ) -> Result<PublishedAppSummary, String> {
        self.require_bound(account, snapshot)?;
        let fingerprint = passcode
            .as_deref()
            .map(|value| serde_json::json!(self.index.passcode_fingerprint(value)))
            .unwrap_or(serde_json::json!(false));
        let args = serde_json::json!([account, snapshot, visibility, fingerprint]);
        if request_id.is_empty() {
            return Err("invalid_request".into());
        }
        check_passcode(visibility, passcode.as_deref())?;
        let hash = canonical_sha256(&args).map_err(|_| "invalid_request")?;
        let _guard = self.gate.lock().await;
        match self.index.begin_request(request_id, "visibility", &hash)? {
            RequestState::Done(reply) => {
                return serde_json::from_str(&reply)
                    .map_err(|_| "publish_index_corrupt".to_owned())?;
            }
            RequestState::InFlight => {}
            RequestState::New => {}
        }
        let result = async {
            let mut s = self
                .index
                .list(account)?
                .into_iter()
                .find(|s| {
                    s.snapshot_id.as_str() == snapshot && s.state == PublishedSnapshotState::Active
                })
                .ok_or("not_found")?;
            if !self.matches_transport(&s)? {
                return Err("publish_unavailable".into());
            }
            if let Some((_, prior, _, _, _)) = self
                .index
                .visibility_intents()?
                .into_iter()
                .find(|(id, prior, _, _, _)| id == snapshot && prior != request_id)
            {
                self.reconcile_one(snapshot, &prior).await?;
            }
            let seq = self.index.visibility_intent(
                snapshot,
                request_id,
                visibility,
                passcode.is_some(),
            )?;
            if self
                .transport
                .set_visibility(snapshot, visibility, passcode, seq)
                .await
                .is_err()
            {
                self.reconcile_one(snapshot, request_id).await?;
                return match self.index.begin_request(request_id, "visibility", &hash)? {
                    RequestState::Done(reply) => serde_json::from_str(&reply)
                        .map_err(|_| "publish_index_corrupt".to_owned())?,
                    _ => Err("visibility_unconfirmed".into()),
                };
            }
            self.apply_visibility(&mut s, visibility);
            self.index.complete_visibility(&s, request_id, None)?;
            Ok(s)
        }
        .await;
        if result
            .as_ref()
            .is_err_and(|error| error != "visibility_unconfirmed")
            && !self
                .index
                .visibility_intents()?
                .iter()
                .any(|(_, request, _, _, _)| request == request_id)
        {
            self.index.finish_request(
                request_id,
                &serde_json::to_string(&result).map_err(|_| "publish_index_io")?,
            )?;
        }
        self.changed.notify_waiters();
        result
    }
    fn apply_visibility(&self, s: &mut PublishedAppSummary, visibility: ArtifactPublishVisibility) {
        s.visibility = visibility;
        s.url = if visibility == ArtifactPublishVisibility::PrivateOwnerOnly {
            None
        } else {
            Some(format!("{}/a/{}", self.destination, s.snapshot_id.as_str()))
        };
    }
    async fn reconcile_one(&self, snapshot: &str, request: &str) -> Result<(), String> {
        let Some((_, _, _, _, seq)) = self
            .index
            .visibility_intents()?
            .into_iter()
            .find(|(id, r, _, _, _)| id == snapshot && r == request)
        else {
            return Ok(());
        };
        let Some((_, mut s)) = self
            .index
            .all()?
            .into_iter()
            .find(|(_, s)| s.snapshot_id.as_str() == snapshot)
        else {
            return Err("publish_index_corrupt".into());
        };
        if !self.matches_transport(&s)? || s.state != PublishedSnapshotState::Active {
            return Err("visibility_unconfirmed".into());
        }
        let remote = self
            .transport
            .snapshot(snapshot)
            .await
            .map_err(|_| "visibility_unconfirmed")?;
        if remote.state != PublishedSnapshotState::Active || remote.seq < 0 {
            return Err("visibility_unconfirmed".into());
        }
        let barrier = self
            .transport
            .barrier(snapshot, seq)
            .await
            .map_err(|_| "visibility_unconfirmed")?;
        if barrier.seq < 0
            || (barrier.applied && (barrier.seq != seq || barrier.superseded))
            || (!barrier.applied && barrier.seq <= seq)
        {
            return Err("visibility_unconfirmed".into());
        }
        self.apply_visibility(&mut s, barrier.visibility);
        if barrier.applied {
            self.index
                .complete_visibility(&s, request, Some(barrier.seq))?;
        } else {
            self.index
                .fail_visibility(&s, request, "visibility_failed", barrier.seq)?;
        }
        Ok(())
    }
    async fn reconcile_visibility(&self) -> Result<(), String> {
        let mut failure = None;
        for (snapshot, request, _, _, _) in self.index.visibility_intents()? {
            if let Err(error) = self.reconcile_one(&snapshot, &request).await
                && error != "visibility_unconfirmed"
            {
                failure.get_or_insert(error);
            }
        }
        self.changed.notify_waiters();
        failure.map_or(Ok(()), Err)
    }
    pub async fn owner_link_request(
        &self,
        request_id: &str,
        account: &str,
        snapshot: &str,
    ) -> Result<PublishedAppOpenResult, String> {
        self.require_bound(account, snapshot)?;
        if request_id.is_empty() {
            return Err("invalid_request".into());
        }
        // Owner links are bearer credentials. A retry mints a fresh link rather
        // than persisting the original link in the request ledger.
        self.owner_link(account, snapshot).await
    }
    pub async fn unpublish(
        &self,
        account: &str,
        snapshot: &str,
    ) -> Result<PublishedAppSummary, String> {
        let _guard = self.gate.lock().await;
        let s = self
            .index
            .list(account)?
            .into_iter()
            .find(|s| s.snapshot_id.as_str() == snapshot)
            .ok_or("not_found")?;
        if !self.matches_transport(&s)? {
            return Err("publish_unavailable".into());
        }
        self.revoke_locked(s).await
    }
    pub async fn owner_link(
        &self,
        account: &str,
        snapshot: &str,
    ) -> Result<PublishedAppOpenResult, String> {
        let _guard = self.gate.lock().await;
        let s = self
            .index
            .list(account)?
            .into_iter()
            .find(|s| {
                s.snapshot_id.as_str() == snapshot && s.state == PublishedSnapshotState::Active
            })
            .ok_or("not_found")?;
        if !self.matches_transport(&s)? {
            return Err("publish_unavailable".into());
        }
        self.transport.owner_link(s.snapshot_id.as_str()).await
    }
}
fn check_passcode(
    visibility: ArtifactPublishVisibility,
    passcode: Option<&str>,
) -> Result<(), String> {
    match (visibility, passcode) {
        (ArtifactPublishVisibility::PasscodeProtected, Some(s))
            if (8..=128).contains(&s.chars().count()) =>
        {
            Ok(())
        }
        (ArtifactPublishVisibility::PasscodeProtected, _) | (_, Some(_)) => {
            Err("invalid_passcode".into())
        }
        (_, None) => Ok(()),
    }
}

#[cfg(test)]
#[path = "service_tests.rs"]
mod tests;
