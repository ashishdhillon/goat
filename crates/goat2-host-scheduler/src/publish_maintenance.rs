//! Publication recovery and expiration are owned by the host scheduler.
use crate::publish_transport::NetGuardPublishTransport;

struct InstalledServiceGuard {
    data_dir: std::path::PathBuf,
    service: Arc<PublishService>,
}
impl Drop for InstalledServiceGuard {
    fn drop(&mut self) {
        registry::uninstall_if_current(&self.data_dir, &self.service);
    }
}
use goat2_host_assets::artifact_snapshot::publish::{
    index::PublishIndex, registry, service::PublishService, transport::PublishTransport,
};
use goat2_host_core::core::Host;
use std::{
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub fn start(host: &Host) {
    if host.is_shutting_down() {
        return;
    }
    let store = host.artifact_store().cloned();
    let host = host.clone();
    let tracked_host = host.clone();
    let handle = tokio::spawn(async move {
        let data_dir = &host.options().data_dir;
        let transport = NetGuardPublishTransport::from_env();
        let _approval_token = transport
            .token()
            .and_then(|token| host.approval_values().register(token));
        let Some(store) = store else {
            while !host.is_shutting_down() {
                tokio::time::sleep(Duration::from_secs(600)).await;
            }
            return;
        };
        let index = loop {
            match PublishIndex::open(data_dir) {
                Ok(index) => break index,
                Err(_) => {
                    tracing::warn!("publish index unavailable");
                    tokio::time::sleep(Duration::from_secs(600)).await;
                    if host.is_shutting_down() {
                        return;
                    }
                }
            }
        };
        let configured = transport.configured();
        let destination = transport.destination();
        let account_id = if configured {
            loop {
                match transport.account_id().await {
                    Ok(account) => break account,
                    Err(_) => {
                        tracing::warn!("publish account unavailable");
                        tokio::time::sleep(Duration::from_secs(600)).await;
                        if host.is_shutting_down() {
                            return;
                        }
                    }
                }
            }
        } else {
            String::new()
        };
        let service = Arc::new(
            PublishService::new(
                Arc::new(index),
                Arc::new(store),
                Arc::new(transport),
                configured,
                destination,
            )
            .with_account_id(account_id),
        );
        while registry::install(data_dir, Arc::clone(&service))
            .await
            .is_err()
        {
            tracing::warn!("publish recovery failed");
            tokio::time::sleep(Duration::from_secs(600)).await;
            if host.is_shutting_down() {
                return;
            }
        }
        let _installed = InstalledServiceGuard {
            data_dir: data_dir.clone(),
            service: Arc::clone(&service),
        };
        loop {
            tokio::time::sleep(Duration::from_secs(600)).await;
            if host.is_shutting_down() {
                return;
            }
            if !registry::get(data_dir).is_ok_and(|current| Arc::ptr_eq(&current, &service)) {
                return;
            }
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis()
                .try_into()
                .unwrap_or(u64::MAX);
            if service.sweep_expired(now).await.is_err() {
                tracing::warn!("publish expiration sweep failed");
            }
        }
    });
    tracked_host.track(&handle);
}

#[cfg(test)]
mod tests {
    use super::*;
    use goat2_host_assets::artifact_snapshot::publish::transport::fake::FakeTransport;
    use goat2_host_store::artifacts::{ArtifactStore, ArtifactStoreConfig};

    #[tokio::test]
    async fn registry_admits_only_recovered_service_and_replaces_it() {
        let dir = tempfile::tempdir().unwrap();
        assert!(registry::get(dir.path()).is_err());
        let store = Arc::new(
            ArtifactStore::open(ArtifactStoreConfig::new(dir.path(), "test-host"))
                .unwrap()
                .0,
        );
        let index = Arc::new(PublishIndex::open(dir.path()).unwrap());
        let make = || {
            Arc::new(PublishService::new(
                index.clone(),
                store.clone(),
                Arc::new(FakeTransport::default()),
                true,
                "https://example.invalid".into(),
            ))
        };
        let first = make();
        assert!(!first.is_recovered());
        registry::install(dir.path(), first.clone()).await.unwrap();
        assert!(first.is_recovered());
        assert!(Arc::ptr_eq(&registry::get(dir.path()).unwrap(), &first));
        let second = make();
        registry::install(dir.path(), second.clone()).await.unwrap();
        assert!(second.is_recovered());
        assert!(Arc::ptr_eq(&registry::get(dir.path()).unwrap(), &second));
        registry::uninstall_if_current(dir.path(), &first);
        assert!(Arc::ptr_eq(&registry::get(dir.path()).unwrap(), &second));
        registry::uninstall_if_current(dir.path(), &second);
        assert!(registry::get(dir.path()).is_err());
    }
}
