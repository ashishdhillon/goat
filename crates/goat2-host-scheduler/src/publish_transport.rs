//! Authenticated, DNS-pinned transport to the published-apps worker.
use async_trait::async_trait;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use goat2_contracts::{ArtifactPublishVisibility, PublishedAppOpenResult};
use goat2_host_assets::artifact_snapshot::{
    publish::transport::{PublishTransport, UploadReceipt, UploadRequest},
    published::PublishGate,
};
use goat2_host_mcp::oauth::net_guard::{EndpointPolicy, NetGuard};
use reqwest::{Method, Url};
use serde_json::{Value, json};
use std::sync::Arc;

#[async_trait]
trait HttpSender: Send + Sync {
    async fn send(
        &self,
        method: Method,
        url: Url,
        token: &str,
        body: Option<Value>,
    ) -> Result<(reqwest::StatusCode, Value), ()>;
}

struct GuardedSender(NetGuard);
#[async_trait]
impl HttpSender for GuardedSender {
    async fn send(
        &self,
        method: Method,
        url: Url,
        token: &str,
        body: Option<Value>,
    ) -> Result<(reqwest::StatusCode, Value), ()> {
        let checked = self
            .0
            .check(url.as_str(), EndpointPolicy::PUBLIC)
            .await
            .map_err(|_| ())?;
        let client = self.0.client_for(&checked).map_err(|_| ())?;
        let mut request = client.request(method, url).bearer_auth(token);
        if let Some(body) = body {
            request = request.json(&body);
        }
        let response = request.send().await.map_err(|_| ())?;
        let status = response.status();
        let value = response.json::<Value>().await.unwrap_or(Value::Null);
        Ok((status, value))
    }
}

pub struct NetGuardPublishTransport {
    endpoint: Option<Url>,
    token: Option<String>,
    sender: Arc<dyn HttpSender>,
}

impl std::fmt::Debug for NetGuardPublishTransport {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NetGuardPublishTransport")
            .field("configured", &self.configured())
            .field("token", &"[redacted]")
            .finish()
    }
}

impl NetGuardPublishTransport {
    pub fn from_env() -> Self {
        let endpoint = PublishGate::from_env()
            .ok()
            .and_then(|g| g.target().ok().map(|e| e.url().clone()));
        let token = std::env::var("GOAT2_ARTIFACTS_PUBLISH_TOKEN")
            .ok()
            .filter(|t| !t.trim().is_empty());
        Self {
            endpoint,
            token,
            sender: Arc::new(GuardedSender(NetGuard::system())),
        }
    }
    pub fn configured(&self) -> bool {
        self.endpoint.is_some() && self.token.is_some()
    }
    pub fn account_id(&self) -> Option<String> {
        self.token
            .as_ref()
            .filter(|_| self.configured())
            .map(|token| {
                let hash = goat2_host_assets::artifact_snapshot::sha256_hex(token.as_bytes());
                format!("acct_{}", &hash[..16])
            })
    }
    pub fn destination(&self) -> String {
        self.endpoint
            .as_ref()
            .filter(|_| self.configured())
            .map(|url| url.origin().ascii_serialization())
            .unwrap_or_default()
    }
    fn url(&self, id: &str, suffix: Option<&str>) -> Result<Url, String> {
        if !id.starts_with("pub_")
            || id.len() != 36
            || !id[4..]
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err("invalid_request".into());
        }
        let mut url = self.endpoint.clone().ok_or("publish_not_configured")?;
        if url.scheme() != "https" {
            return Err("invalid_request".into());
        }
        url.set_path(&format!(
            "/v1/snapshots/{id}{}",
            suffix.map(|s| format!("/{s}")).unwrap_or_default()
        ));
        url.set_query(None);
        url.set_fragment(None);
        Ok(url)
    }
    async fn send(
        &self,
        method: Method,
        id: &str,
        suffix: Option<&str>,
        body: Option<Value>,
        revocation: bool,
    ) -> Result<Value, String> {
        let err = || {
            if revocation {
                "remote_unconfirmed"
            } else {
                "publish_unavailable"
            }
        };
        let url = self
            .url(id, suffix)
            .map_err(|error| if revocation { err().to_owned() } else { error })?;
        let token = self.token.as_ref().ok_or_else(|| err().to_string())?;
        let (status, value) = self
            .sender
            .send(method, url, token, body)
            .await
            .map_err(|_| err().to_string())?;
        response_result(status, value, revocation)
    }
}

fn response_result(
    status: reqwest::StatusCode,
    value: Value,
    revocation: bool,
) -> Result<Value, String> {
    if status.is_success() {
        return Ok(value);
    }
    if revocation {
        return Err("remote_unconfirmed".into());
    }
    let code = value.get("code").and_then(Value::as_str).unwrap_or("");
    let code = match code {
        "not_found" => "not_found",
        "invalid_request"
        | "invalid_snapshot_id"
        | "invalid_visibility"
        | "invalid_passcode"
        | "invalid_expiry"
        | "invalid_content" => "invalid_request",
        "snapshot_too_large" | "app_quota_exceeded" | "byte_quota_exceeded" => "quota_exceeded",
        "sha256_mismatch" => "integrity_failed",
        "snapshot_fenced" => "revoked",
        "snapshot_conflict" => "already_exists",
        _ => "publish_unavailable",
    };
    Err(code.into())
}

#[async_trait]
impl PublishTransport for NetGuardPublishTransport {
    async fn put(&self, request: UploadRequest) -> Result<UploadReceipt, String> {
        let id = request.manifest.snapshot_id.as_str().to_owned();
        let mut body = json!({"manifest": request.manifest, "contentBase64": STANDARD.encode(&request.body), "publishedSha256": request.manifest.published_sha256, "visibility": request.manifest.visibility, "expiresAtMs": request.manifest.expires_at_ms});
        if let Some(passcode) = request.passcode {
            body["passcode"] = json!(passcode);
        }
        self.send(Method::PUT, &id, None, Some(body), false).await?;
        Ok(UploadReceipt {
            url: format!("{}/a/{id}", self.destination()),
        })
    }
    async fn delete(&self, id: &str) -> Result<(), String> {
        self.send(Method::DELETE, id, None, None, true)
            .await
            .map(|_| ())
    }
    async fn fence_revoked(&self, id: &str) -> Result<(), String> {
        self.send(Method::POST, id, Some("fence-revoked"), None, true)
            .await
            .map(|_| ())
    }
    async fn set_visibility(
        &self,
        id: &str,
        visibility: ArtifactPublishVisibility,
        passcode: Option<String>,
    ) -> Result<(), String> {
        let mut body = json!({"visibility": visibility});
        if let Some(passcode) = passcode {
            body["passcode"] = json!(passcode);
        }
        self.send(Method::POST, id, Some("visibility"), Some(body), false)
            .await
            .map(|_| ())
    }
    async fn owner_link(&self, id: &str) -> Result<PublishedAppOpenResult, String> {
        let result = self
            .send(Method::POST, id, Some("owner-link"), None, false)
            .await?;
        serde_json::from_value(result).map_err(|_| "publish_unavailable".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    type RecordedCall = (Method, Url, String, Option<Value>);
    #[derive(Default)]
    struct RecordingSender(Mutex<Vec<RecordedCall>>);
    #[async_trait]
    impl HttpSender for RecordingSender {
        async fn send(
            &self,
            method: Method,
            url: Url,
            token: &str,
            body: Option<Value>,
        ) -> Result<(reqwest::StatusCode, Value), ()> {
            self.0
                .lock()
                .unwrap()
                .push((method, url, token.to_owned(), body));
            Ok((
                reqwest::StatusCode::OK,
                json!({"url":"https://example.com/o/one", "expiresAtMs":60000}),
            ))
        }
    }
    #[test]
    fn account_id_is_derived_from_configured_token() {
        let mut transport = NetGuardPublishTransport {
            endpoint: Some(Url::parse("https://example.com").unwrap()),
            token: Some("token".into()),
            sender: Arc::new(RecordingSender::default()),
        };
        assert_eq!(
            transport.account_id().as_deref(),
            Some("acct_3c469e9d6c5875d3")
        );
        transport.token = None;
        assert_eq!(transport.account_id(), None);
    }
    #[tokio::test]
    async fn sends_worker_routes_and_payloads_via_injected_http() {
        use goat2_contracts::{ArtifactId, ArtifactKind, PublishedSnapshotId};
        use goat2_host_assets::artifact_snapshot::publish::manifest::ExternalPublishedManifest;
        let sender = Arc::new(RecordingSender::default());
        let t = NetGuardPublishTransport {
            endpoint: Some(Url::parse("https://example.com/base").unwrap()),
            token: Some("token".into()),
            sender: sender.clone(),
        };
        let id = format!("pub_{}", "a".repeat(32));
        let manifest = ExternalPublishedManifest {
            snapshot_id: PublishedSnapshotId::new(id.clone()),
            artifact_id: ArtifactId::new("art_1"),
            version: 1,
            kind: ArtifactKind::Html,
            title: "title".into(),
            metadata: Default::default(),
            published_sha256: "digest".into(),
            bytes: 4,
            visibility: ArtifactPublishVisibility::PasscodeProtected,
            created_at_ms: 1,
            expires_at_ms: 99,
        };
        t.put(UploadRequest {
            manifest,
            body: b"body".to_vec(),
            passcode: Some("passcode".into()),
        })
        .await
        .unwrap();
        t.set_visibility(&id, ArtifactPublishVisibility::AnyoneWithLink, None)
            .await
            .unwrap();
        t.owner_link(&id).await.unwrap();
        t.delete(&id).await.unwrap();
        t.fence_revoked(&id).await.unwrap();
        let calls = sender.0.lock().unwrap();
        assert_eq!(calls.len(), 5);
        assert_eq!(calls[0].0, Method::PUT);
        assert_eq!(calls[0].1.path(), format!("/v1/snapshots/{id}"));
        assert_eq!(calls[0].2, "token");
        let body = calls[0].3.as_ref().unwrap();
        assert_eq!(body["contentBase64"], "Ym9keQ==");
        assert_eq!(body["publishedSha256"], "digest");
        assert_eq!(body["passcode"], "passcode");
        assert_eq!(calls[1].1.path(), format!("/v1/snapshots/{id}/visibility"));
        assert!(calls[1].3.as_ref().unwrap().get("passcode").is_none());
        assert_eq!(calls[2].1.path(), format!("/v1/snapshots/{id}/owner-link"));
        assert_eq!(calls[3].0, Method::DELETE);
        assert_eq!(
            calls[4].1.path(),
            format!("/v1/snapshots/{id}/fence-revoked")
        );
    }
    #[test]
    fn rejects_insecure_endpoint_and_masks_token() {
        let t = NetGuardPublishTransport {
            endpoint: Some(Url::parse("http://example.com").unwrap()),
            token: Some("private-token".into()),
            sender: Arc::new(GuardedSender(NetGuard::system())),
        };
        assert!(t.url(&format!("pub_{}", "a".repeat(32)), None).is_err());
        assert!(!format!("{t:?}").contains("private-token"));
    }
    #[test]
    fn revocation_failures_are_never_confirmed() {
        let status = reqwest::StatusCode::NOT_FOUND;
        assert_eq!(
            response_result(status, json!({"code":"not_found"}), true).unwrap_err(),
            "remote_unconfirmed"
        );
        assert_eq!(
            response_result(status, json!({"code":"not_found"}), false).unwrap_err(),
            "not_found"
        );
        assert_eq!(
            response_result(status, json!({"code":"secret"}), false).unwrap_err(),
            "publish_unavailable"
        );
        assert_eq!(
            response_result(status, json!({"code":"app_quota_exceeded"}), false).unwrap_err(),
            "quota_exceeded"
        );
        assert_eq!(
            response_result(status, json!({"code":"snapshot_fenced"}), false).unwrap_err(),
            "revoked"
        );
    }
}
