//! Contracts for home widget specifications and snapshots.
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use ts_rs::TS;

pub const HOME_WIDGET_SNAPSHOT_MAX_BYTES: usize = 8192;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum HomeWidgetTemplate {
    MetricGrid,
    StatusList,
    ProgressCard,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
pub enum HomeWidgetDataSource {
    HostMetrics,
    RoutineLastOutput {
        bot_id: Option<String>,
        task_ids: Vec<String>,
    },
    LocalCheckScript {
        script_path: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum HomeWidgetItemStatus {
    Ok,
    Warn,
    Error,
    Idle,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct HomeWidgetItem {
    pub label: String,
    pub value: String,
    pub status: Option<HomeWidgetItemStatus>,
    pub progress_permille: Option<u16>,
    pub sensitive: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct HomeWidgetSpec {
    pub id: String,
    pub title: String,
    pub template: HomeWidgetTemplate,
    pub data_source: HomeWidgetDataSource,
    pub deep_link_route: String,
    pub host_collect_interval_secs: u32,
    pub updated_at_ms: u64,
    pub stale_after_ms: u64,
    pub built_in: bool,
    pub enabled: bool,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}
fn valid_route(route: &str) -> bool {
    route.is_empty()
        || route
            .strip_prefix("bots/")
            .or_else(|| route.strip_prefix("threads/"))
            .is_some_and(valid_id)
}
impl HomeWidgetSpec {
    pub fn validate(&self) -> Result<(), &'static str> {
        if !valid_id(&self.id) {
            return Err("invalid id");
        }
        if self.title.trim().is_empty() || self.title.chars().count() > 80 {
            return Err("invalid title");
        }
        if !valid_route(&self.deep_link_route) {
            return Err("invalid route");
        }
        if !(900..=86400).contains(&self.host_collect_interval_secs) {
            return Err("invalid interval");
        }
        if let HomeWidgetDataSource::RoutineLastOutput { task_ids, .. } = &self.data_source
            && (!(1..=6).contains(&task_ids.len()) || task_ids.iter().any(|id| id.is_empty()))
        {
            return Err("invalid task ids");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct HomeWidgetSnapshot {
    pub spec_id: String,
    pub title: String,
    pub template: HomeWidgetTemplate,
    pub items: Vec<HomeWidgetItem>,
    pub deep_link_route: String,
    pub collected_at_ms: u64,
    pub stale_after_ms: u64,
    pub error: Option<String>,
}
impl HomeWidgetSnapshot {
    pub fn validate(&self) -> Result<(), &'static str> {
        if self.items.len() > 6 {
            return Err("too many items");
        }
        if self
            .items
            .iter()
            .any(|item| item.progress_permille.is_some_and(|p| p > 1000))
        {
            return Err("invalid progress");
        }
        if serde_json::to_vec(self)
            .map_err(|_| "invalid snapshot")?
            .len()
            > HOME_WIDGET_SNAPSHOT_MAX_BYTES
        {
            return Err("snapshot too large");
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, TS, JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct HomeWidgetsResult {
    pub specs: Vec<HomeWidgetSpec>,
    pub snapshots: Vec<HomeWidgetSnapshot>,
    pub available: bool,
}
