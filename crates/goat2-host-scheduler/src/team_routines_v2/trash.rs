//! The 7-day trash of team routine definitions (B-17). Deleting moves the routine's files (v1
//! `.toml`/`.json` or v2 `.v2.json`) into `<dataDir>/team-routines-trash/<receiptId>/` with a
//! manifest; restoring moves them back only when no routine with that id was created meanwhile
//! (a conflict otherwise). Receipts older than 7 days are purged on the next delete or restore.

use std::path::{Path, PathBuf};

use goat2_contracts::TEAM_ROUTINE_TRASH_RETENTION_MS;
use goat2_host_ports::scheduled_tasks::ScheduleError;
use serde::{Deserialize, Serialize};

use super::spec::{TEAM_ROUTINE_V2_DIR, v2_file_name};

/// Folder of deleted definitions.
pub const TEAM_ROUTINE_TRASH_DIR: &str = "team-routines-trash";
const MANIFEST: &str = "manifest.json";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TrashedFile {
    /// `team-routines` or `team-routines-v2`.
    folder: String,
    name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Manifest {
    receipt_id: String,
    routine_id: String,
    format_version: u32,
    deleted_at_ms: i64,
    expires_at_ms: i64,
    files: Vec<TrashedFile>,
}

/// The definition files routine `id` has now (folder, name), and its format.
pub fn definition_files(data_dir: &Path, id: &str) -> (Vec<(String, String)>, u32) {
    let mut found = Vec::new();
    let mut version = 1;
    for (folder, name) in [
        ("team-routines".to_owned(), format!("{id}.toml")),
        ("team-routines".to_owned(), format!("{id}.json")),
        (TEAM_ROUTINE_V2_DIR.to_owned(), v2_file_name(id)),
    ] {
        let path = data_dir.join(&folder).join(&name);
        if std::fs::symlink_metadata(&path).is_ok_and(|m| m.is_file()) {
            if folder == TEAM_ROUTINE_V2_DIR {
                version = 2;
            }
            found.push((folder, name));
        }
    }
    (found, version)
}

fn trash_dir(data_dir: &Path) -> PathBuf {
    data_dir.join(TEAM_ROUTINE_TRASH_DIR)
}

fn is_receipt_id(id: &str) -> bool {
    id.strip_prefix("trd_")
        .is_some_and(|hex| hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn io(context: &str) -> impl Fn(std::io::Error) -> ScheduleError + '_ {
    move |e| ScheduleError::Internal(format!("{context}: {e}"))
}

/// Removes receipts past their 7 days.
pub fn purge_expired(data_dir: &Path, now_ms: i64) {
    let Ok(entries) = std::fs::read_dir(trash_dir(data_dir)) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if !is_receipt_id(&name) {
            continue;
        }
        let expired = read_manifest(data_dir, &name).is_ok_and(|m| now_ms >= m.expires_at_ms);
        if expired && let Err(error) = std::fs::remove_dir_all(entry.path()) {
            tracing::warn!(%error, "expired team routine receipt not removed");
        }
    }
}

fn read_manifest(data_dir: &Path, receipt_id: &str) -> Result<Manifest, ScheduleError> {
    let dir = trash_dir(data_dir).join(receipt_id);
    let raw = goat2_host_kit::durable_fs::read_confined_utf8_file(&dir, MANIFEST, 64 * 1024)
        .map_err(|_| ScheduleError::NotFound(format!("receipt '{receipt_id}' not found")))?;
    serde_json::from_str(&raw).map_err(|e| ScheduleError::Internal(format!("decode receipt: {e}")))
}

/// Moves routine `id`'s files into a new receipt. `NotFound` when it has none.
pub fn trash_definition(
    data_dir: &Path,
    id: &str,
    now_ms: i64,
) -> Result<(String, i64, u32), ScheduleError> {
    purge_expired(data_dir, now_ms);
    let (files, format_version) = definition_files(data_dir, id);
    if files.is_empty() {
        return Err(ScheduleError::NotFound(format!(
            "team routine '{id}' not found"
        )));
    }
    let receipt_id = format!("trd_{}", uuid::Uuid::new_v4().simple());
    let dir = trash_dir(data_dir).join(&receipt_id);
    std::fs::create_dir_all(&dir).map_err(io("create trash receipt"))?;
    let expires_at_ms = now_ms.saturating_add(TEAM_ROUTINE_TRASH_RETENTION_MS);
    let manifest = Manifest {
        receipt_id: receipt_id.clone(),
        routine_id: id.to_owned(),
        format_version,
        deleted_at_ms: now_ms,
        expires_at_ms,
        files: files
            .iter()
            .map(|(folder, name)| TrashedFile {
                folder: folder.clone(),
                name: name.clone(),
            })
            .collect(),
    };
    let bytes = serde_json::to_vec_pretty(&manifest)
        .map_err(|e| ScheduleError::Internal(format!("encode receipt: {e}")))?;
    // The manifest is durable before any file moves, so a crash leaves a restorable receipt.
    goat2_host_kit::durable_fs::write_file_atomic(&dir.join(MANIFEST), &bytes)
        .map_err(io("write trash receipt"))?;
    for (folder, name) in &files {
        goat2_host_kit::durable_fs::rename_durable(
            &data_dir.join(folder).join(name),
            &dir.join(name),
        )
        .map_err(io("move definition to trash"))?;
    }
    Ok((receipt_id, expires_at_ms, format_version))
}

/// Moves a receipt's files back. A conflict when routine `id` has any definition file now (it
/// was created again or changed since the delete); `NotFound` when the receipt expired.
pub fn restore_definition(
    data_dir: &Path,
    receipt_id: &str,
    now_ms: i64,
) -> Result<(String, u32), ScheduleError> {
    if !is_receipt_id(receipt_id) {
        return Err(ScheduleError::NotFound(format!(
            "receipt '{receipt_id}' not found"
        )));
    }
    let manifest = read_manifest(data_dir, receipt_id)?;
    if now_ms >= manifest.expires_at_ms {
        purge_expired(data_dir, now_ms);
        return Err(ScheduleError::NotFound(format!(
            "receipt '{receipt_id}' expired"
        )));
    }
    let (existing, _) = definition_files(data_dir, &manifest.routine_id);
    if !existing.is_empty() {
        return Err(ScheduleError::Conflict(format!(
            "a team routine '{}' exists again; rename or delete it before restoring",
            manifest.routine_id
        )));
    }
    let dir = trash_dir(data_dir).join(receipt_id);
    for file in &manifest.files {
        let folder = data_dir.join(&file.folder);
        std::fs::create_dir_all(&folder).map_err(io("create routine folder"))?;
        goat2_host_kit::durable_fs::rename_durable(&dir.join(&file.name), &folder.join(&file.name))
            .map_err(io("restore definition"))?;
    }
    std::fs::remove_dir_all(&dir).map_err(io("remove restored receipt"))?;
    purge_expired(data_dir, now_ms);
    Ok((manifest.routine_id, manifest.format_version))
}
