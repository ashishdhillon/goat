//! Persistent home widget specifications and latest snapshots.
use goat2_contracts::{
    HomeWidgetDataSource, HomeWidgetSnapshot, HomeWidgetSpec, HomeWidgetTemplate, HomeWidgetsResult,
};
use rusqlite::{Connection, OptionalExtension, params};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex},
};
use tokio::sync::{broadcast, mpsc, oneshot};

#[derive(Debug, thiserror::Error)]
pub enum HomeWidgetError {
    #[error("{0}")]
    Invalid(&'static str),
    #[error(transparent)]
    Sql(#[from] rusqlite::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}

type Result<T> = std::result::Result<T, HomeWidgetError>;
static STORES: LazyLock<Mutex<HashMap<PathBuf, Arc<HomeWidgetStore>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub struct HomeWidgetStore {
    conn: Mutex<Connection>,
    updates: broadcast::Sender<HomeWidgetSnapshot>,
    requests: mpsc::Sender<WidgetRunRequest>,
    receiver: Mutex<Option<mpsc::Receiver<WidgetRunRequest>>>,
}

pub struct WidgetRunRequest {
    pub spec_id: String,
    pub response: oneshot::Sender<Result<HomeWidgetSnapshot>>,
}

impl HomeWidgetStore {
    /// Replace the registry entry for a newly started host.
    pub fn install(data_dir: &Path) -> Result<Arc<Self>> {
        std::fs::create_dir_all(data_dir)?;
        let key = data_dir.canonicalize()?;
        STORES
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&key);
        let conn = Connection::open(key.join("home-widgets.sqlite"))?;
        conn.execute_batch("PRAGMA foreign_keys=ON; CREATE TABLE IF NOT EXISTS specs (id TEXT PRIMARY KEY, json TEXT NOT NULL); CREATE TABLE IF NOT EXISTS snapshots (spec_id TEXT PRIMARY KEY REFERENCES specs(id) ON DELETE CASCADE, json TEXT NOT NULL);")?;
        let seed = HomeWidgetSpec {
            id: "host-overview".into(),
            title: "Host overview".into(),
            template: HomeWidgetTemplate::MetricGrid,
            data_source: HomeWidgetDataSource::HostMetrics,
            deep_link_route: String::new(),
            host_collect_interval_secs: 900,
            updated_at_ms: 0,
            stale_after_ms: 1800000,
            built_in: true,
            enabled: true,
        };
        conn.execute(
            "INSERT OR IGNORE INTO specs(id,json) VALUES (?1,?2)",
            params![seed.id, serde_json::to_string(&seed)?],
        )?;
        let (updates, _) = broadcast::channel(64);
        let (requests, receiver) = mpsc::channel(64);
        let store = Arc::new(Self {
            conn: Mutex::new(conn),
            updates,
            requests,
            receiver: Mutex::new(Some(receiver)),
        });
        STORES
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(key, Arc::clone(&store));
        Ok(store)
    }
    /// Return the installed store, if this host has started its collector.
    pub fn shared(data_dir: &Path) -> Option<Arc<Self>> {
        let key = data_dir.canonicalize().ok()?;
        STORES
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&key)
            .cloned()
    }
    pub fn uninstall_if_current(data_dir: &Path, store: &Arc<Self>) {
        let Ok(key) = data_dir.canonicalize() else {
            return;
        };
        let mut stores = STORES.lock().unwrap_or_else(|e| e.into_inner());
        if stores
            .get(&key)
            .is_some_and(|current| Arc::ptr_eq(current, store))
        {
            stores.remove(&key);
        }
    }
    pub fn take_requests(&self) -> Option<mpsc::Receiver<WidgetRunRequest>> {
        self.receiver
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
    }
    pub async fn run_now(&self, spec_id: &str) -> Result<HomeWidgetSnapshot> {
        let (response, receiver) = oneshot::channel();
        self.requests
            .send(WidgetRunRequest {
                spec_id: spec_id.to_owned(),
                response,
            })
            .await
            .map_err(|_| HomeWidgetError::Invalid("widget collector unavailable"))?;
        receiver
            .await
            .map_err(|_| HomeWidgetError::Invalid("widget collector unavailable"))?
    }
    pub fn subscribe(&self) -> broadcast::Receiver<HomeWidgetSnapshot> {
        self.updates.subscribe()
    }
    pub fn list(&self) -> Result<HomeWidgetsResult> {
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let mut specs_query = conn.prepare("SELECT json FROM specs ORDER BY id")?;
        let specs = specs_query
            .query_map([], |r| r.get::<_, String>(0))?
            .map(|row| Ok(serde_json::from_str(&row?)?))
            .collect::<Result<Vec<HomeWidgetSpec>>>()?;
        let mut snapshots_query = conn.prepare("SELECT json FROM snapshots ORDER BY spec_id")?;
        let snapshots = snapshots_query
            .query_map([], |r| r.get::<_, String>(0))?
            .map(|row| Ok(serde_json::from_str(&row?)?))
            .collect::<Result<Vec<HomeWidgetSnapshot>>>()?;
        Ok(HomeWidgetsResult {
            specs,
            snapshots,
            available: true,
        })
    }
    /// `enable_script` records an explicit user choice, never an implicit default.
    pub fn upsert(&self, mut spec: HomeWidgetSpec, enable_script: bool) -> Result<()> {
        if matches!(
            spec.data_source,
            HomeWidgetDataSource::LocalCheckScript { .. }
        ) && !enable_script
        {
            spec.enabled = false;
        }
        spec.validate().map_err(HomeWidgetError::Invalid)?;
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let previous: Option<String> = conn
            .query_row("SELECT json FROM specs WHERE id=?1", [&spec.id], |r| {
                r.get(0)
            })
            .optional()?;
        if let Some(previous) = previous {
            let old: HomeWidgetSpec = serde_json::from_str(&previous)?;
            if old.built_in {
                let mut allowed = old;
                allowed.enabled = spec.enabled;
                allowed.updated_at_ms = spec.updated_at_ms;
                if allowed != spec {
                    return Err(HomeWidgetError::Invalid(
                        "built-in widget can only be enabled or disabled",
                    ));
                }
            }
        }
        conn.execute("INSERT INTO specs(id,json) VALUES (?1,?2) ON CONFLICT(id) DO UPDATE SET json=excluded.json", params![spec.id, serde_json::to_string(&spec)?])?;
        Ok(())
    }
    pub fn delete(&self, id: &str) -> Result<()> {
        if id.is_empty()
            || id.len() > 64
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        {
            return Err(HomeWidgetError::Invalid("invalid id"));
        }
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let previous: Option<String> = conn
            .query_row("SELECT json FROM specs WHERE id=?1", [id], |r| r.get(0))
            .optional()?;
        if let Some(previous) = previous {
            let spec: HomeWidgetSpec = serde_json::from_str(&previous)?;
            spec.validate().map_err(HomeWidgetError::Invalid)?;
            if spec.built_in {
                return Err(HomeWidgetError::Invalid(
                    "built-in widget cannot be deleted",
                ));
            }
            conn.execute("DELETE FROM specs WHERE id=?1", [id])?;
        }
        Ok(())
    }
    pub fn save_snapshot(&self, snapshot: HomeWidgetSnapshot) -> Result<()> {
        snapshot.validate().map_err(HomeWidgetError::Invalid)?;
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        conn.execute("INSERT INTO snapshots(spec_id,json) VALUES (?1,?2) ON CONFLICT(spec_id) DO UPDATE SET json=excluded.json", params![snapshot.spec_id, serde_json::to_string(&snapshot)?])?;
        drop(conn);
        let _ = self.updates.send(snapshot);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn home_widgets_seed_and_registry_replacement() {
        let dir = tempfile::tempdir().unwrap();
        let first = HomeWidgetStore::install(dir.path()).unwrap();
        assert_eq!(first.list().unwrap().specs[0].id, "host-overview");
        assert!(first.delete("host-overview").is_err());
        let second = HomeWidgetStore::install(dir.path()).unwrap();
        assert!(!std::sync::Arc::ptr_eq(&first, &second));
        assert!(std::sync::Arc::ptr_eq(
            &second,
            &HomeWidgetStore::shared(dir.path()).unwrap()
        ));
        HomeWidgetStore::uninstall_if_current(dir.path(), &first);
        assert!(HomeWidgetStore::shared(dir.path()).is_some());
        HomeWidgetStore::uninstall_if_current(dir.path(), &second);
        assert!(HomeWidgetStore::shared(dir.path()).is_none());
    }
    #[test]
    fn home_widgets_script_requires_explicit_enable_and_snapshot_broadcasts() {
        let dir = tempfile::tempdir().unwrap();
        let store = HomeWidgetStore::install(dir.path()).unwrap();
        let mut spec = store.list().unwrap().specs.remove(0);
        spec.id = "custom".into();
        spec.built_in = false;
        spec.data_source = HomeWidgetDataSource::LocalCheckScript {
            script_path: "/test/check".into(),
        };
        store.upsert(spec.clone(), false).unwrap();
        assert!(
            !store
                .list()
                .unwrap()
                .specs
                .iter()
                .find(|s| s.id == "custom")
                .unwrap()
                .enabled
        );
        store.upsert(spec, true).unwrap();
        assert!(
            store
                .list()
                .unwrap()
                .specs
                .iter()
                .find(|s| s.id == "custom")
                .unwrap()
                .enabled
        );
        let mut receiver = store.subscribe();
        let snapshot = HomeWidgetSnapshot {
            spec_id: "custom".into(),
            title: "Check".into(),
            template: HomeWidgetTemplate::MetricGrid,
            items: vec![],
            deep_link_route: String::new(),
            collected_at_ms: 1,
            stale_after_ms: 100,
            error: None,
        };
        store.save_snapshot(snapshot.clone()).unwrap();
        assert_eq!(receiver.try_recv().unwrap(), snapshot);
        assert_eq!(store.list().unwrap().snapshots, vec![snapshot]);
        store.delete("custom").unwrap();
        assert!(store.list().unwrap().snapshots.is_empty());
    }
}
