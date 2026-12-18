//! Collection of local home widget snapshots.
use goat2_contracts::{
    HomeWidgetDataSource, HomeWidgetItem, HomeWidgetItemStatus, HomeWidgetSnapshot, HomeWidgetSpec,
    HomeWidgetTemplate, RunId, ThreadId,
};
use goat2_host_core::{core::Host, scheduled_tasks::ScheduledTaskService};
use goat2_host_ports::scheduled_tasks::TaskView;
use goat2_host_store::home_widgets::{HomeWidgetError, HomeWidgetStore};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex, Weak},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::io::AsyncReadExt;

static REFRESHERS: LazyLock<Mutex<HashMap<PathBuf, Weak<WidgetRefresher>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

struct InstalledStoreGuard {
    data_dir: PathBuf,
    store: Arc<HomeWidgetStore>,
}
impl Drop for InstalledStoreGuard {
    fn drop(&mut self) {
        HomeWidgetStore::uninstall_if_current(&self.data_dir, &self.store);
    }
}

pub struct WidgetRefresher {
    host: Host,
    service: Arc<ScheduledTaskService>,
    store: Arc<HomeWidgetStore>,
    started: Instant,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}
fn due(now: u64, last: u64, interval: u32) -> bool {
    now.saturating_sub(last) >= u64::from(interval.max(900)) * 1000
}
fn jitter_secs(id: &str) -> u32 {
    id.bytes().fold(0_u32, |hash, byte| {
        hash.wrapping_mul(31).wrapping_add(u32::from(byte))
    }) % 60
}
fn shrink(snapshot: &mut HomeWidgetSnapshot) {
    while snapshot.validate().is_err() && !snapshot.items.is_empty() {
        snapshot.items.pop();
    }
}
fn bounded(s: &str) -> String {
    s.chars().take(200).collect()
}
fn sanitize_items(items: &mut Vec<HomeWidgetItem>, redact: impl Fn(&str) -> String) {
    for item in items.iter_mut() {
        item.label = bounded(&redact(&item.label));
        item.value = bounded(&redact(&item.value));
    }
    items.truncate(6);
}
fn item(label: &str, value: &str, status: HomeWidgetItemStatus) -> HomeWidgetItem {
    HomeWidgetItem {
        label: label.to_owned(),
        value: value.to_owned(),
        status: Some(status),
        progress_permille: None,
        sensitive: false,
    }
}

impl WidgetRefresher {
    pub fn shared(data_dir: &Path) -> Option<Arc<Self>> {
        let key = data_dir.canonicalize().ok()?;
        REFRESHERS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&key)
            .and_then(Weak::upgrade)
    }
    pub fn start(service: &Arc<ScheduledTaskService>, host: &Host) -> Result<(), HomeWidgetError> {
        if host.is_shutting_down() {
            return Ok(());
        }
        let store = HomeWidgetStore::install(&host.options().data_dir)?;
        let mut requests = store
            .take_requests()
            .ok_or(HomeWidgetError::Invalid("widget collector unavailable"))?;
        let refresher = Arc::new(Self {
            host: host.clone(),
            service: Arc::clone(service),
            store,
            started: Instant::now(),
        });
        let key = host.options().data_dir.canonicalize()?;
        REFRESHERS
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(key, Arc::downgrade(&refresher));
        let host_clone = host.clone();
        let guard = InstalledStoreGuard {
            data_dir: host.options().data_dir.clone(),
            store: Arc::clone(&refresher.store),
        };
        let handle = tokio::spawn(async move {
            let _guard = guard;
            loop {
                if host_clone.is_shutting_down()
                    || !Self::shared(&host_clone.options().data_dir)
                        .is_some_and(|current| Arc::ptr_eq(&current, &refresher))
                {
                    break;
                }
                if let Err(error) = refresher.tick().await {
                    tracing::warn!(%error, "widget collection failed");
                }
                let sleep = tokio::time::sleep(Duration::from_secs(60));
                tokio::pin!(sleep);
                loop {
                    tokio::select! {
                        _ = &mut sleep => break,
                        request = requests.recv() => match request {
                            Some(request) => { let result = refresher.run_now(&request.spec_id).await; let _ = request.response.send(result); },
                            None => return,
                        }
                    }
                }
            }
        });
        host.track(&handle);
        Ok(())
    }
    async fn tick(&self) -> Result<(), HomeWidgetError> {
        let tasks = self
            .service
            .list_tasks(None)
            .map_err(|_| HomeWidgetError::Invalid("cannot list routines"))?;
        self.derive_bot_specs(&tasks)?;
        let state = self.store.list()?;
        for spec in state.specs.iter().filter(|s| s.enabled) {
            let last = state
                .snapshots
                .iter()
                .find(|s| s.spec_id == spec.id)
                .map_or(0, |s| s.collected_at_ms);
            if last == 0
                || due(
                    now_ms(),
                    last,
                    spec.host_collect_interval_secs
                        .saturating_add(jitter_secs(&spec.id)),
                )
            {
                self.collect(spec, &tasks).await?;
            }
        }
        Ok(())
    }
    pub async fn run_now(&self, spec_id: &str) -> Result<HomeWidgetSnapshot, HomeWidgetError> {
        let tasks = self
            .service
            .list_tasks(None)
            .map_err(|_| HomeWidgetError::Invalid("cannot list routines"))?;
        let spec = self
            .store
            .list()?
            .specs
            .into_iter()
            .find(|s| s.id == spec_id && s.enabled)
            .ok_or(HomeWidgetError::Invalid("widget unavailable or disabled"))?;
        self.collect(&spec, &tasks).await?;
        self.store
            .list()?
            .snapshots
            .into_iter()
            .find(|snapshot| snapshot.spec_id == spec_id)
            .ok_or(HomeWidgetError::Invalid("widget snapshot unavailable"))
    }
    fn derive_bot_specs(&self, tasks: &[TaskView]) -> Result<(), HomeWidgetError> {
        let state = self.store.list()?;
        let mut wanted = HashSet::new();
        for bot in self
            .host
            .bots_snapshot()
            .into_iter()
            .filter(|b| b.archived_at.is_none())
        {
            let ids: Vec<String> = tasks
                .iter()
                .filter(|task| {
                    task.bound_thread_id
                        .as_deref()
                        .and_then(|id| self.host.store().card(&ThreadId::new(id.to_owned())))
                        .and_then(|card| card.bot_id)
                        .as_ref()
                        == Some(&bot.bot_id)
                })
                .take(6)
                .map(|task| task.scheduled_task_id.clone())
                .collect();
            if ids.is_empty() {
                continue;
            }
            let id = format!("bot-{}", bot.bot_id.as_str());
            let existing = state.specs.iter().find(|s| s.id == id);
            let spec = HomeWidgetSpec {
                id: id.clone(),
                title: bot.name.chars().take(80).collect(),
                template: HomeWidgetTemplate::StatusList,
                data_source: HomeWidgetDataSource::RoutineLastOutput {
                    bot_id: Some(bot.bot_id.as_str().to_owned()),
                    task_ids: ids,
                },
                deep_link_route: format!("bots/{}", bot.bot_id.as_str()),
                host_collect_interval_secs: 900,
                updated_at_ms: now_ms(),
                stale_after_ms: 1800000,
                built_in: false,
                enabled: existing.is_none_or(|s| s.enabled),
            };
            spec.validate().map_err(HomeWidgetError::Invalid)?;
            wanted.insert(id);
            self.store.upsert(spec, false)?;
        }
        for spec in state.specs {
            if matches!(
                spec.data_source,
                HomeWidgetDataSource::RoutineLastOutput {
                    bot_id: Some(_),
                    ..
                }
            ) && spec.id.starts_with("bot-")
                && !wanted.contains(&spec.id)
            {
                self.store.delete(&spec.id)?;
            }
        }
        Ok(())
    }
    async fn collect(
        &self,
        spec: &HomeWidgetSpec,
        tasks: &[TaskView],
    ) -> Result<(), HomeWidgetError> {
        let mut items = match &spec.data_source {
            HomeWidgetDataSource::HostMetrics => vec![
                item(
                    "Uptime",
                    &format!("{} min", self.started.elapsed().as_secs() / 60),
                    HomeWidgetItemStatus::Ok,
                ),
                item(
                    "Running runs",
                    &self.host.watch_active_runs().borrow().to_string(),
                    HomeWidgetItemStatus::Ok,
                ),
                item(
                    "Active threads",
                    &self.host.busy_threads().to_string(),
                    HomeWidgetItemStatus::Ok,
                ),
                item(
                    "Bots",
                    &self.host.bots_snapshot().len().to_string(),
                    HomeWidgetItemStatus::Ok,
                ),
                match self.host.pressure().disk_available_bytes {
                    Some(bytes) => item(
                        "Disk free",
                        &format!("{} GiB", bytes / (1024 * 1024 * 1024)),
                        HomeWidgetItemStatus::Ok,
                    ),
                    None => item("Disk free", "Unavailable", HomeWidgetItemStatus::Idle),
                },
            ],
            HomeWidgetDataSource::RoutineLastOutput { task_ids, .. } => task_ids
                .iter()
                .filter_map(|id| tasks.iter().find(|t| &t.scheduled_task_id == id))
                .map(|task| {
                    let output = task
                        .last_run
                        .as_ref()
                        .and_then(|r| Some((r.thread_id.as_ref()?, r.run_id.as_ref()?)))
                        .and_then(|(tid, rid)| {
                            crate::routine_output::read_redacted_last_assistant_output(
                                &self.host,
                                &ThreadId::new(tid.clone()),
                                &RunId::new(rid.clone()),
                            )
                        });
                    let mut item = match output {
                        Some(value) => item(
                            &task.title,
                            value.lines().next().unwrap_or(""),
                            match task.last_run.as_ref().map(|run| run.status.as_str()) {
                                Some("failed") => HomeWidgetItemStatus::Error,
                                Some("running") => HomeWidgetItemStatus::Warn,
                                _ => HomeWidgetItemStatus::Ok,
                            },
                        ),
                        None => item(&task.title, "No output yet", HomeWidgetItemStatus::Idle),
                    };
                    item.sensitive = true;
                    item
                })
                .collect(),
            HomeWidgetDataSource::LocalCheckScript { script_path } => run_script(script_path).await,
        };
        let redact =
            |s: &str| goat2_secret_redaction::redact_text(&self.host.approval_values().redact(s));
        sanitize_items(&mut items, redact);
        let mut snapshot = HomeWidgetSnapshot {
            spec_id: spec.id.clone(),
            title: redact(&spec.title),
            template: spec.template,
            items,
            deep_link_route: spec.deep_link_route.clone(),
            collected_at_ms: now_ms(),
            stale_after_ms: spec.stale_after_ms,
            error: None,
        };
        shrink(&mut snapshot);
        self.store.save_snapshot(snapshot)
    }
}

async fn run_script(path: &str) -> Vec<HomeWidgetItem> {
    run_script_after_spawn(path, std::future::ready(())).await
}

async fn run_script_after_spawn(
    path: &str,
    ready: impl std::future::Future<Output = ()>,
) -> Vec<HomeWidgetItem> {
    use goat2_engine_api::spawn_guard::NoConsoleWindow as _;
    let mut cmd = tokio::process::Command::new(path);
    goat2_engine_api::process::scrub_host_runtime_env(cmd.as_std_mut());
    goat2_engine_api::process::scrub_inherited_env_for_child_tool(cmd.as_std_mut());
    cmd.no_console_window()
        .kill_on_drop(true)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null());
    #[cfg(unix)]
    cmd.process_group(0);
    let Ok(mut child) = goat2_engine_api::spawn_guard::OwnedChild::spawn(&mut cmd) else {
        return vec![item(
            "Check",
            "Check failed or timed out",
            HomeWidgetItemStatus::Error,
        )];
    };
    let mut group = goat2_engine_api::GroupGuard::new(child.id());
    let stdout = child.stdout.take();
    let mut reader = tokio::spawn(async move {
        let mut stdout = stdout?;
        let mut output = Vec::new();
        let mut overflow = false;
        let mut chunk = [0; 8192];
        while let Ok(n) = stdout.read(&mut chunk).await {
            if n == 0 {
                break;
            }
            let room = 65536usize.saturating_sub(output.len());
            overflow |= n > room;
            output.extend_from_slice(&chunk[..n.min(room)]);
        }
        if overflow { None } else { Some(output) }
    });
    ready.await;
    let status = tokio::time::timeout(Duration::from_secs(10), child.wait()).await;
    group.kill_now();
    if !matches!(status, Ok(Ok(status)) if status.success()) {
        let _ = child.kill().await;
        let _ = child.wait().await;
        reader.abort();
        return vec![item(
            "Check",
            "Check failed or timed out",
            HomeWidgetItemStatus::Error,
        )];
    }
    let bytes = match tokio::time::timeout(Duration::from_secs(2), &mut reader).await {
        Ok(Ok(Some(bytes))) => bytes,
        _ => {
            reader.abort();
            return vec![item(
                "Check",
                "Check output unavailable",
                HomeWidgetItemStatus::Error,
            )];
        }
    };
    if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes)
        && let Some(items) = value
            .get("items")
            .and_then(|v| serde_json::from_value::<Vec<HomeWidgetItem>>(v.clone()).ok())
    {
        return items;
    }
    let text = String::from_utf8_lossy(&bytes);
    let mut item = item(
        "Check",
        text.lines().next().unwrap_or(""),
        HomeWidgetItemStatus::Ok,
    );
    item.sensitive = true;
    vec![item]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[tokio::test]
    async fn disabled_script_is_never_spawned() {
        use crate::{
            core::HostOptions,
            engine::fake::{FakeEngine, FakeScript},
            stall::StallRecorder,
            store::LaneAStore,
        };
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let (thread_store, _) = LaneAStore::open(dir.path()).unwrap();
        let host = Host::open(
            HostOptions::new(
                dir.path().to_path_buf(),
                1,
                "token".into(),
                dir.path().display().to_string(),
            ),
            Arc::new(thread_store),
            Arc::new(FakeEngine::new(FakeScript::default())),
            StallRecorder::open(dir.path()).unwrap(),
        )
        .unwrap();
        let service = ScheduledTaskService::open(dir.path(), None).unwrap();
        let store = HomeWidgetStore::install(dir.path()).unwrap();
        let marker = dir.path().join("spawned");
        let script = dir.path().join("check.sh");
        std::fs::write(
            &script,
            format!("#!/bin/sh\nprintf spawned > '{}'\n", marker.display()),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let spec = HomeWidgetSpec {
            id: "disabled-script".into(),
            title: "Check".into(),
            template: HomeWidgetTemplate::StatusList,
            data_source: HomeWidgetDataSource::LocalCheckScript {
                script_path: script.to_string_lossy().into_owned(),
            },
            deep_link_route: String::new(),
            host_collect_interval_secs: 900,
            updated_at_ms: 0,
            stale_after_ms: 1800000,
            built_in: false,
            enabled: true,
        };
        store.upsert(spec, false).unwrap();
        let refresher = WidgetRefresher {
            host: host.clone(),
            service,
            store: store.clone(),
            started: Instant::now(),
        };
        let bot = crate::bot::registry::create_bot(
            &host,
            "Widget bot".into(),
            "Widget test".into(),
            goat2_contracts::BotFace {
                shape: "circle".into(),
                color: "#000000".into(),
                goat: false,
                image_url: None,
                image_crop: None,
            },
            goat2_contracts::ModelSelection {
                instance_id: "fake".into(),
                model: "fake".into(),
                options: None,
            },
            goat2_contracts::BotRole::Member,
        )
        .unwrap();
        refresher
            .service
            .create_task(crate::CreateTaskRequest {
                project_id: "default".into(),
                title: "Routine".into(),
                prompt: "Check".into(),
                bound_thread_id: Some(bot.session_thread_id.to_string()),
                ..Default::default()
            })
            .unwrap();
        let tasks = refresher.service.list_tasks(None).unwrap();
        refresher.derive_bot_specs(&tasks).unwrap();
        let bot_spec = format!("bot-{}", bot.bot_id.as_str());
        let spec = store
            .list()
            .unwrap()
            .specs
            .into_iter()
            .find(|s| s.id == bot_spec)
            .unwrap();
        refresher.collect(&spec, &tasks).await.unwrap();
        let snapshot = store
            .list()
            .unwrap()
            .snapshots
            .into_iter()
            .find(|s| s.spec_id == bot_spec)
            .unwrap();
        assert_eq!(snapshot.items[0].label, "Routine");
        assert!(snapshot.items[0].sensitive);
        assert!(
            store
                .list()
                .unwrap()
                .specs
                .iter()
                .any(|spec| spec.id == bot_spec)
        );
        crate::bot::registry::update_bot(&host, &bot.bot_id, |bot| {
            bot.archived_at = Some("2026-01-01T00:00:00Z".into())
        })
        .unwrap();
        refresher.derive_bot_specs(&tasks).unwrap();
        assert!(
            !store
                .list()
                .unwrap()
                .specs
                .iter()
                .any(|spec| spec.id == bot_spec)
        );
        assert!(refresher.run_now("disabled-script").await.is_err());
        refresher.tick().await.unwrap();
        assert!(!marker.exists());
        let thread = ThreadId::new("thr_widget_output");
        let run = RunId::new("run_widget_output");
        assert!(
            crate::routine_output::read_redacted_last_assistant_output(&host, &thread, &run)
                .is_none()
        );
        host.store()
            .create(&thread, crate::test_store::created())
            .unwrap();
        let secret = "ghp_0123456789abcdefghijklmnopqrstuvwxyzAB";
        let message = crate::engine::fake::assistant_item(
            &thread,
            &goat2_contracts::ItemId::new("output"),
            "turn",
            secret,
        );
        host.store()
            .append(
                &thread,
                vec![goat2_contracts::LogEvent::ItemCompleted(Box::new(
                    goat2_contracts::ItemCompleted {
                        run_id: run.clone(),
                        item: message,
                        engine_locator: None,
                        blob: None,
                    },
                ))],
            )
            .unwrap();
        let output =
            crate::routine_output::read_redacted_last_assistant_output(&host, &thread, &run)
                .unwrap();
        assert!(!output.contains(secret));
        host.store()
            .append(&thread, crate::test_store::filler(65))
            .unwrap();
        assert!(
            crate::routine_output::read_redacted_last_assistant_output(&host, &thread, &run)
                .is_none()
        );
        HomeWidgetStore::uninstall_if_current(dir.path(), &store);
        WidgetRefresher::start(&refresher.service, &host).unwrap();
        assert!(HomeWidgetStore::shared(dir.path()).is_some());
        host.shutdown().await;
        assert!(HomeWidgetStore::shared(dir.path()).is_none());
    }
    #[test]
    fn item_redaction_precedes_truncation() {
        let secret = "a-private-approval-value";
        let mut items = vec![item(
            "status",
            &format!("{}{}", "x".repeat(190), secret),
            HomeWidgetItemStatus::Ok,
        )];
        sanitize_items(&mut items, |text| text.replace(secret, "[REDACTED]"));
        assert!(!items[0].value.contains(secret));
        assert!(items[0].value.contains("[REDACTED]"));
        assert!(items[0].value.chars().count() <= 200);
    }
    #[test]
    fn cadence_has_fifteen_minute_floor() {
        assert!(!due(899_999, 0, 1));
        assert!(due(900_000, 0, 1));
        assert!(!due(900_000, 0, 1800));
        let jitter = jitter_secs("host-overview");
        assert!((1..60).contains(&jitter));
        assert!(!due((900 + u64::from(jitter)) * 1000 - 1, 0, 900 + jitter));
        assert!(due((900 + u64::from(jitter)) * 1000, 0, 900 + jitter));
    }
    #[test]
    fn oversized_snapshot_is_shrunk_to_contract_limit() {
        let mut snapshot = HomeWidgetSnapshot {
            spec_id: "x".into(),
            title: "x".into(),
            template: HomeWidgetTemplate::StatusList,
            items: vec![
                item(
                    &"a".repeat(3000),
                    &"b".repeat(3000),
                    HomeWidgetItemStatus::Ok
                );
                6
            ],
            deep_link_route: String::new(),
            collected_at_ms: 0,
            stale_after_ms: 0,
            error: None,
        };
        assert!(snapshot.validate().is_err());
        shrink(&mut snapshot);
        assert!(snapshot.validate().is_ok());
        assert!(snapshot.items.len() < 6);
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn unstructured_script_output_is_sensitive() {
        use std::os::unix::fs::PermissionsExt;
        if std::env::var_os("GOAT2_WIDGET_TEST_CHILD").is_none() {
            let mut child = std::process::Command::new(std::env::current_exe().unwrap());
            goat2_engine_api::process::scrub_host_runtime_env(&mut child);
            let result = child
                .arg("--exact")
                .arg("widget_refresh::tests::unstructured_script_output_is_sensitive")
                .env("GOAT2_WIDGET_TEST_CHILD", "1")
                .env("AWS_SECRET_ACCESS_KEY", "synthetic-widget-test")
                .output()
                .unwrap();
            assert!(
                result.status.success(),
                "child test failed: {}",
                String::from_utf8_lossy(&result.stdout)
            );
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("check.sh");
        let ready = dir.path().join("ready");
        std::fs::write(&script, format!("#!/bin/sh\nprintf ready > '{}'\nif [ -n \"$AWS_SECRET_ACCESS_KEY\" ]; then printf 'present\\n'; else printf 'absent\\n'; fi\n", ready.display())).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let items = run_script_after_spawn(script.to_str().unwrap(), async {
            tokio::time::timeout(Duration::from_secs(10), async {
                while !ready.exists() {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
            })
            .await
            .expect("script did not start");
        })
        .await;
        assert_eq!(items[0].value, "absent");
        assert!(items[0].sensitive);
    }
    #[cfg(unix)]
    #[tokio::test]
    async fn script_timeout_after_child_started() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("check.sh");
        let ready = dir.path().join("ready");
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\nprintf ready > '{}'\nsleep 60\n",
                ready.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let path = script.to_string_lossy().into_owned();
        let (start_deadline, deadline_ready) = tokio::sync::oneshot::channel();
        let task = tokio::spawn(async move {
            run_script_after_spawn(&path, async {
                let _ = deadline_ready.await;
            })
            .await
        });
        tokio::time::timeout(Duration::from_secs(10), async {
            while !ready.exists() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("script did not start");
        start_deadline.send(()).unwrap();
        let items = tokio::time::timeout(Duration::from_secs(15), task)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(items[0].status, Some(HomeWidgetItemStatus::Error));
    }
}
