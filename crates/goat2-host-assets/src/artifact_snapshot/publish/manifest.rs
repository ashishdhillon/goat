use std::collections::BTreeMap;

use goat2_contracts::{
    ArtifactId, ArtifactKind, ArtifactPublishVisibility, PublishFinding, PublishFindingField,
    PublishFindingKind, PublishedSnapshotId,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::super::{
    published::{FindingKind, scan},
    sha256_hex,
};

/// Public metadata for a redacted, immutable snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExternalPublishedManifest {
    pub snapshot_id: PublishedSnapshotId,
    pub artifact_id: ArtifactId,
    pub version: u32,
    pub kind: ArtifactKind,
    pub title: String,
    pub metadata: BTreeMap<String, String>,
    pub published_sha256: String,
    pub bytes: u64,
    pub visibility: ArtifactPublishVisibility,
    pub created_at_ms: u64,
    pub expires_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScannedFields {
    pub body: String,
    pub title: String,
    pub metadata: BTreeMap<String, String>,
    pub findings: Vec<PublishFinding>,
}

pub fn scan_fields(body: &str, title: &str, metadata: &BTreeMap<String, String>) -> ScannedFields {
    let mut findings = Vec::new();
    let mut field = |text: &str, field: PublishFindingField| {
        let result = scan(text);
        findings.extend(result.findings.into_iter().map(|finding| PublishFinding {
            line: finding.line,
            kind: match finding.kind {
                FindingKind::Secret => PublishFindingKind::Secret,
                FindingKind::LocalPath => PublishFindingKind::LocalPath,
            },
            field,
        }));
        result.published_text
    };
    let body = field(body, PublishFindingField::Body);
    let title = field(title, PublishFindingField::Title);
    let metadata = metadata
        .iter()
        .map(|(key, value)| (key.clone(), field(value, PublishFindingField::Metadata)))
        .collect();
    ScannedFields {
        body,
        title,
        metadata,
        findings,
    }
}

/// Serializes recursively sorted JSON object keys for stable content hashes.
pub fn canonical_json(value: &Value) -> Result<Vec<u8>, serde_json::Error> {
    fn sort(value: &Value) -> Value {
        match value {
            Value::Object(object) => {
                let sorted: BTreeMap<_, _> = object
                    .iter()
                    .map(|(key, value)| (key.clone(), sort(value)))
                    .collect();
                Value::Object(sorted.into_iter().collect())
            }
            Value::Array(items) => Value::Array(items.iter().map(sort).collect()),
            other => other.clone(),
        }
    }
    serde_json::to_vec(&sort(value))
}

pub fn canonical_sha256(value: &Value) -> Result<String, serde_json::Error> {
    Ok(sha256_hex(&canonical_json(value)?))
}
