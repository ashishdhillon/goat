//! Process registry: a service is visible only after recovery succeeds.
use super::service::PublishService;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};

fn registry() -> &'static Mutex<HashMap<PathBuf, Arc<PublishService>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<PathBuf, Arc<PublishService>>>> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}
fn key(path: &Path) -> Result<PathBuf, String> {
    std::fs::canonicalize(path).map_err(|_| "publish_unavailable".into())
}
pub async fn install(data_dir: &Path, service: Arc<PublishService>) -> Result<(), String> {
    let path = key(data_dir)?;
    registry()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&path);
    service.recover().await?;
    registry()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(path, service);
    Ok(())
}
pub fn get(data_dir: &Path) -> Result<Arc<PublishService>, String> {
    registry()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&key(data_dir)?)
        .cloned()
        .ok_or_else(|| "publish_unavailable".into())
}

/// Remove only this host's service, leaving a newer host's replacement intact.
pub fn uninstall_if_current(data_dir: &Path, service: &Arc<PublishService>) {
    let Ok(path) = key(data_dir) else { return };
    let mut entries = registry().lock().unwrap_or_else(|e| e.into_inner());
    if entries
        .get(&path)
        .is_some_and(|current| Arc::ptr_eq(current, service))
    {
        entries.remove(&path);
    }
}
