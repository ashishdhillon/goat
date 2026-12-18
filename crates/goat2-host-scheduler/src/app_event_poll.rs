//! GitHub polling source of app event routines (B-05). Every 5 minutes, per polled routine and
//! repository: issues and pull requests from the issues endpoint, oldest first from a composite
//! (updated_at, number) cursor that belongs to that routine and starts at its activation. A
//! retryable admission failure keeps the cursor at the last admitted item; a truncated page
//! resumes from there next time.

use goat2_contracts::{AppEventAttemptOutcome, AppEventProvider, AppEventTransport};
use goat2_host_channels::app_event_sink::AppEventEnvelope;
use goat2_host_ports::scheduled_tasks::store::AttemptRecord;

use crate::app_events::now_ms;
use crate::core::Host;
use crate::runner::Runner;
use crate::{StoredSchedule, TaskRecord};

/// Items requested per GitHub harvest page.
const GITHUB_PAGE: u8 = 100;

fn iso(ms: i64) -> String {
    chrono::DateTime::<chrono::Utc>::from_timestamp_millis(ms)
        .unwrap_or_else(chrono::Utc::now)
        .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}

/// Cursor key of one routine's polled repository.
fn cursor_key(task_id: &str, forge_host: &str, repo: &str) -> String {
    format!("github:{task_id}:{forge_host}/{repo}")
}

impl Runner {
    /// One GitHub polling pass over every polled GitHub routine. A routine that is off loses
    /// its cursors, so turning it on again starts from that moment instead of replaying.
    pub(crate) async fn poll_github_once(&self, host: &Host) {
        let tasks = match self
            .store()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .list_tasks(None)
        {
            Ok(tasks) => tasks,
            Err(_) => return,
        };
        for task in &tasks {
            let StoredSchedule::AppEvent {
                provider: AppEventProvider::Github,
                connection_id,
                config,
                ..
            } = &task.schedule
            else {
                continue;
            };
            if config.transport != Some(AppEventTransport::Poll) {
                continue;
            }
            let Some(forge_host) = connection_id.strip_prefix("github:") else {
                continue;
            };
            if !task.enabled {
                let _ = self
                    .store()
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .delete_app_event_cursors(&format!("github:{}:", task.id));
                continue;
            }
            for repo in config.repositories.iter().flatten() {
                if host.is_shutting_down() {
                    return;
                }
                self.poll_github_task_repo(host, task, forge_host, &repo.to_ascii_lowercase())
                    .await;
            }
        }
    }

    async fn poll_github_task_repo(
        &self,
        host: &Host,
        task: &TaskRecord,
        forge_host: &str,
        repo: &str,
    ) {
        let key = cursor_key(&task.id, forge_host, repo);
        let stored = self
            .store()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .app_event_cursor(&key);
        let cursor = match stored {
            Ok(Some(raw)) => match serde_json::from_str::<ItemCursor>(&raw) {
                Ok(cursor) => cursor,
                Err(_) => {
                    tracing::warn!("github app event cursor unreadable; poll skipped");
                    return;
                }
            },
            // First poll of this routine: start at its activation so past activity never runs.
            Ok(None) => ItemCursor {
                updated_at: iso(task.updated_at_ms),
                number: 0,
            },
            Err(err) => {
                tracing::warn!(%err, "github app event cursor read failed; poll skipped");
                return;
            }
        };
        let connection = format!("github:{forge_host}");
        let input = goat2_host_core::forge::host::RepoActivityHarvestInput {
            cwd: None,
            host: forge_host.to_owned(),
            repository: repo.to_owned(),
            watermark_iso: None,
            // Pull requests come through the issues endpoint (oldest first); the newest-first
            // pull request list is not used.
            pr_watermark_iso: Some(iso(now_ms())),
            issue_watermark_iso: Some(cursor.updated_at.clone()),
            limit: Some(GITHUB_PAGE),
            include_pull_requests_in_issues: true,
        };
        let source = self.app_event_catalog_source();
        let harvest = match host.forge().harvest_repo_activity(input).await {
            Ok(h) => {
                if let Some(source) = source {
                    source.note_source_health(&connection, true);
                }
                h
            }
            Err(err) => {
                use goat2_host_core::forge::host::ForgeHostError as E;
                if matches!(err, E::Unavailable(_) | E::Disabled(_))
                    && let Some(source) = source
                {
                    source.note_source_health(&connection, false);
                }
                tracing::debug!(error = %err, "github app event poll failed");
                return;
            }
        };
        let items: Vec<PolledItem> = harvest
            .issues
            .iter()
            .map(|i| PolledItem {
                kind: if i.is_pull_request {
                    "pull_request"
                } else {
                    "issues"
                },
                number: i.number,
                updated_at: i.updated_at.clone(),
                title: i.title.clone(),
                state: i.state.clone(),
                author: i.author_login.clone(),
                url: i.html_url.clone(),
            })
            .collect();
        let next = self.admit_polled(
            &connection,
            repo,
            &items,
            Some(cursor.clone()),
            harvest.issues_truncated,
            &task.id,
        );
        if next.as_ref() != Some(&cursor)
            && let Some(next) = next
            && let Ok(json) = serde_json::to_string(&next)
        {
            let _ = self
                .store()
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .set_app_event_cursor(&key, &json, now_ms());
        }
    }

    fn record_poll_skip(&self, task_id: &str, event_type: &str, reason: &str) {
        let _ = self
            .store()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .record_app_event_attempt(&AttemptRecord {
                task_id,
                provider: AppEventProvider::Github,
                event_type,
                received_at_ms: now_ms(),
                outcome: AppEventAttemptOutcome::Skipped,
                reason: Some(reason),
                firing_id: None,
                summary: None,
            });
    }

    /// Admits polled items for one routine in order; returns the cursor after the last admitted
    /// item. A retryable failure stops the batch so later items are offered again next time.
    /// Only when a full page shares the cursor's own second (more than one page of updates in
    /// one second) does the cursor move one second on, and that is recorded as skipped.
    pub(crate) fn admit_polled(
        &self,
        connection: &str,
        repo: &str,
        items: &[PolledItem],
        cursor: Option<ItemCursor>,
        truncated: bool,
        task_id: &str,
    ) -> Option<ItemCursor> {
        let mut current = cursor;
        let mut progressed = false;
        for item in items {
            let position = ItemCursor {
                updated_at: item.updated_at.clone(),
                number: item.number,
            };
            if current.as_ref().is_some_and(|c| position <= *c) {
                continue;
            }
            let envelope = AppEventEnvelope {
                provider: AppEventProvider::Github,
                connection_id: connection.to_owned(),
                account_id: None,
                event_type: item.kind.to_owned(),
                channel_id: None,
                conversation_key: Some(format!("{repo}#{}", item.number)),
                sender_id: Some(item.author.clone()),
                dedup_key: format!(
                    "{connection}/{repo}:{}:{}:{}",
                    item.kind, item.number, item.updated_at
                ),
                text: format!(
                    "GitHub {} #{} in {repo} ({}) by {}: {}\n{}",
                    item.kind, item.number, item.state, item.author, item.title, item.url
                ),
                payload: serde_json::json!({
                    "repository": repo, "number": item.number, "state": item.state,
                    "title": item.title, "author": item.author, "url": item.url,
                    "updatedAt": item.updated_at, "kind": item.kind,
                }),
                ingress_signature_verified: true,
                received_at_ms: now_ms(),
            };
            match self.admit_app_event(envelope, Some(task_id)) {
                Ok(_) => {
                    current = Some(position);
                    progressed = true;
                }
                Err(err) => {
                    tracing::warn!(%err, "github app event admission failed; cursor kept");
                    return current;
                }
            }
        }
        if truncated && !progressed {
            let base = current.clone()?;
            let stuck_in_one_second = items.iter().all(|i| i.updated_at == base.updated_at);
            if !stuck_in_one_second {
                return current;
            }
            self.record_poll_skip(
                task_id,
                items.first().map_or("issues", |i| i.kind),
                "github_page_overflow",
            );
            let bumped = chrono::DateTime::parse_from_rfc3339(&base.updated_at)
                .map(|t| {
                    (t + chrono::Duration::seconds(1))
                        .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
                })
                .unwrap_or(base.updated_at.clone());
            return Some(ItemCursor {
                updated_at: bumped,
                number: 0,
            });
        }
        current
    }
}

#[derive(Debug, Clone)]
pub(crate) struct PolledItem {
    pub(crate) kind: &'static str,
    pub(crate) number: u64,
    pub(crate) updated_at: String,
    pub(crate) title: String,
    pub(crate) state: String,
    pub(crate) author: String,
    pub(crate) url: String,
}

/// Position of the last admitted item: (updated_at, number), compared in that order.
#[derive(
    Debug, Clone, Default, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize,
)]
pub(crate) struct ItemCursor {
    pub(crate) updated_at: String,
    pub(crate) number: u64,
}
