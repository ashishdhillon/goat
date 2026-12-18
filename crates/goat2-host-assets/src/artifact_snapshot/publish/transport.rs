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
    ) -> Result<(), String>;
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
            Ok(RemoteSnapshot {
                visibility: object.manifest.visibility,
                state: PublishedSnapshotState::Active,
            })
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
            request.passcode = None;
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
            Ok(())
        }
        async fn set_visibility(
            &self,
            id: &str,
            visibility: ArtifactPublishVisibility,
            passcode: Option<String>,
        ) -> Result<(), String> {
            self.check("visibility").await?;
            let mut objects = self.objects.lock().await;
            let object = objects.get_mut(id).ok_or("not_found")?;
            object.manifest.visibility = visibility;
            let _ = passcode;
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
