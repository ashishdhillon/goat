//! The network boundary. Implementations own authentication and TLS.
use super::manifest::ExternalPublishedManifest;
use async_trait::async_trait;
use goat2_contracts::{ArtifactPublishVisibility, PublishedAppOpenResult, PublishedSnapshotState};

#[derive(Clone)]
pub struct UploadRequest {
    pub manifest: ExternalPublishedManifest,
    pub body: Vec<u8>,
    pub passcode: Option<String>,
}
impl std::fmt::Debug for UploadRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UploadRequest")
            .field("manifest", &self.manifest)
            .field("body_bytes", &self.body.len())
            .field("passcode", &self.passcode.as_ref().map(|_| "[redacted]"))
            .finish()
    }
}
#[derive(Debug, Clone)]
pub struct UploadReceipt {
    pub url: String,
}
#[derive(Debug, Clone, serde::Deserialize)]
pub struct RemoteSnapshot {
    pub visibility: ArtifactPublishVisibility,
    pub state: PublishedSnapshotState,
    pub seq: i64,
}
#[derive(Debug, Clone, serde::Deserialize)]
pub struct VisibilityBarrier {
    pub visibility: ArtifactPublishVisibility,
    pub seq: i64,
    pub applied: bool,
    #[serde(default)]
    pub superseded: bool,
}
#[async_trait]
pub trait PublishTransport: Send + Sync {
    async fn account_id(&self) -> Result<String, String>;
    async fn put(&self, request: UploadRequest) -> Result<UploadReceipt, String>;
    async fn snapshot(&self, snapshot_id: &str) -> Result<RemoteSnapshot, String>;
    async fn delete(&self, snapshot_id: &str) -> Result<(), String>;
    async fn fence_revoked(&self, snapshot_id: &str) -> Result<(), String>;
    async fn set_visibility(
        &self,
        snapshot_id: &str,
        visibility: ArtifactPublishVisibility,
        passcode: Option<String>,
        seq: i64,
    ) -> Result<(), String>;
    async fn barrier(
        &self,
        snapshot_id: &str,
        pending_seq: i64,
    ) -> Result<VisibilityBarrier, String>;
    async fn owner_link(&self, snapshot_id: &str) -> Result<PublishedAppOpenResult, String>;
}

#[cfg(any(test, feature = "test-support"))]
pub mod fake {
    use super::*;
    use std::collections::{HashMap, HashSet};
    use tokio::sync::{Mutex, Notify};

    #[derive(Default)]
    pub struct FakeTransport {
        pub objects: Mutex<HashMap<String, UploadRequest>>,
        pub seqs: Mutex<HashMap<String, i64>>,
        pub passcodes: Mutex<HashMap<String, String>>,
        pub pause_visibility: std::sync::atomic::AtomicBool,
        pub delayed_after_snapshot: std::sync::atomic::AtomicBool,
        pub visibility_started: Notify,
        pub resume_visibility: Notify,
        pub tombstones: Mutex<HashSet<String>>,
        pub fail: Mutex<Option<String>>,
        pub pause_put: std::sync::atomic::AtomicBool,
        pub put_started: Notify,
        pub resume_put: Notify,
    }
    impl FakeTransport {
        async fn check(&self, operation: &str) -> Result<(), String> {
            let fail = self.fail.lock().await;
            if fail.as_deref() == Some(operation)
                || (fail.as_deref() == Some("visibility_and_snapshot")
                    && matches!(operation, "visibility" | "snapshot"))
                || (fail.as_deref() == Some("visibility_after_commit_and_snapshot")
                    && operation == "snapshot")
                || (fail.as_deref() == Some("put_and_fence")
                    && matches!(operation, "put" | "fence"))
            {
                Err("transport_failure".into())
            } else {
                Ok(())
            }
        }
    }
    #[async_trait]
    impl PublishTransport for FakeTransport {
        async fn account_id(&self) -> Result<String, String> {
            Ok("account".into())
        }
        async fn snapshot(&self, id: &str) -> Result<RemoteSnapshot, String> {
            self.check("snapshot").await?;
            let objects = self.objects.lock().await;
            let object = objects.get(id).ok_or("not_found")?;
            let remote = RemoteSnapshot {
                visibility: object.manifest.visibility,
                state: PublishedSnapshotState::Active,
                seq: *self.seqs.lock().await.get(id).unwrap_or(&0),
            };
            drop(objects);
            if self
                .delayed_after_snapshot
                .swap(false, std::sync::atomic::Ordering::AcqRel)
            {
                self.set_visibility(id, ArtifactPublishVisibility::AnyoneWithLink, None, 1)
                    .await?;
            }
            Ok(remote)
        }
        async fn put(&self, mut request: UploadRequest) -> Result<UploadReceipt, String> {
            self.check("put").await?;
            if self.pause_put.load(std::sync::atomic::Ordering::Acquire) {
                self.put_started.notify_one();
                self.resume_put.notified().await;
            }
            let id = request.manifest.snapshot_id.as_str().to_owned();
            let tombstones = self.tombstones.lock().await;
            if tombstones.contains(&id) {
                return Err("revoked".into());
            }
            if let Some(passcode) = request.passcode.take() {
                self.passcodes.lock().await.insert(id.clone(), passcode);
            }
            self.objects.lock().await.insert(id.clone(), request);
            Ok(UploadReceipt {
                url: format!("https://example.invalid/a/{id}"),
            })
        }
        async fn delete(&self, id: &str) -> Result<(), String> {
            self.check("delete").await?;
            self.fence_revoked(id).await
        }
        async fn fence_revoked(&self, id: &str) -> Result<(), String> {
            self.check("fence").await?;
            let mut tombstones = self.tombstones.lock().await;
            tombstones.insert(id.to_owned());
            self.objects.lock().await.remove(id);
            self.passcodes.lock().await.remove(id);
            Ok(())
        }
        async fn set_visibility(
            &self,
            id: &str,
            visibility: ArtifactPublishVisibility,
            passcode: Option<String>,
            seq: i64,
        ) -> Result<(), String> {
            self.check("visibility").await?;
            if self
                .pause_visibility
                .load(std::sync::atomic::Ordering::Acquire)
            {
                self.visibility_started.notify_one();
                self.resume_visibility.notified().await;
            }
            let mut objects = self.objects.lock().await;
            let object = objects.get_mut(id).ok_or("not_found")?;
            let mut seqs = self.seqs.lock().await;
            let stored = seqs.entry(id.to_owned()).or_default();
            if seq <= *stored {
                return Err("stale_visibility_change".into());
            }
            *stored = seq;
            object.manifest.visibility = visibility;
            let mut passcodes = self.passcodes.lock().await;
            if let Some(passcode) = passcode {
                passcodes.insert(id.to_owned(), passcode);
            } else {
                passcodes.remove(id);
            }
            if self.fail.lock().await.as_deref().is_some_and(|value| {
                matches!(
                    value,
                    "visibility_after_commit" | "visibility_after_commit_and_snapshot"
                )
            }) {
                return Err("transport_failure".into());
            }
            Ok(())
        }
        async fn barrier(&self, id: &str, pending_seq: i64) -> Result<VisibilityBarrier, String> {
            self.check("barrier").await?;
            let objects = self.objects.lock().await;
            let object = objects.get(id).ok_or("not_found")?;
            let mut seqs = self.seqs.lock().await;
            let stored = seqs.entry(id.to_owned()).or_default();
            let applied = *stored == pending_seq;
            let superseded = *stored > pending_seq;
            if *stored < pending_seq {
                *stored = pending_seq.checked_add(1).ok_or("invalid_request")?;
            }
            Ok(VisibilityBarrier {
                visibility: object.manifest.visibility,
                seq: *stored,
                applied,
                superseded,
            })
        }
        async fn owner_link(&self, id: &str) -> Result<PublishedAppOpenResult, String> {
            self.check("owner_link").await?;
            if !self.objects.lock().await.contains_key(id) {
                return Err("not_found".into());
            }
            Ok(PublishedAppOpenResult {
                url: format!("https://example.invalid/o/{id}"),
                expires_at_ms: 60_000,
            })
        }
    }
}
