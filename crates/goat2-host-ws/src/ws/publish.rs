//! Person-only publication commands, kept at the authenticated connection boundary.
use super::*;
use goat2_contracts::{CommandValue, PublishQuotaView, PublishedAppsResult};
use goat2_host_assets::artifact_snapshot::publish::registry;

pub(super) fn is_publish(frame: &ClientFrame) -> bool {
    matches!(
        frame,
        ClientFrame::ScanArtifactForPublish { .. }
            | ClientFrame::PublishArtifactSnapshot { .. }
            | ClientFrame::UnpublishArtifactSnapshot { .. }
            | ClientFrame::ListPublishedApps { .. }
            | ClientFrame::UpdatePublishedAppVisibility { .. }
            | ClientFrame::OpenPublishedApp { .. }
    )
}

pub(super) async fn command(
    host: Arc<dyn WsHost>,
    tx: Tx,
    frame: ClientFrame,
    session: Option<String>,
    alive: Arc<AtomicBool>,
) {
    let req_id = match &frame {
        ClientFrame::ScanArtifactForPublish { req_id, .. }
        | ClientFrame::PublishArtifactSnapshot { req_id, .. }
        | ClientFrame::UnpublishArtifactSnapshot { req_id, .. }
        | ClientFrame::ListPublishedApps { req_id, .. }
        | ClientFrame::UpdatePublishedAppVisibility { req_id, .. }
        | ClientFrame::OpenPublishedApp { req_id, .. } => req_id.clone(),
        _ => return,
    };
    let result = execute(host, frame, session, alive).await;
    match result {
        Ok(value) => send(&tx, HostFrame::command_ok(req_id, value)),
        Err(reason) => {
            let error = publication_error(reason);
            send(&tx, HostFrame::command_err(req_id, error));
        }
    }
}

fn publication_error(reason: String) -> goat2_contracts::CommandError {
    let mut error = crate::api::command_error(
        crate::api::Reason::InvalidRequest,
        "Publication request could not be completed",
    );
    error.retryable = reason == "visibility_unconfirmed";
    error.reason = if reason.len() <= 80
        && reason
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
    {
        reason
    } else {
        "publish_unavailable".into()
    };
    error
}

async fn execute(
    host: Arc<dyn WsHost>,
    frame: ClientFrame,
    session: Option<String>,
    alive: Arc<AtomicBool>,
) -> Result<CommandValue, String> {
    let session = session.ok_or("person_only")?;
    if !alive.load(Ordering::Acquire) {
        return Err("person_only".into());
    }
    let dir = host.storage_measure_dir();
    let service = dir.as_ref().and_then(|dir| registry::get(dir).ok());
    let mut value = CommandValue::default();
    if service
        .as_ref()
        .is_none_or(|service| !service.configured || service.account_id.is_empty())
        && matches!(frame, ClientFrame::ListPublishedApps { .. })
    {
        value.published_apps = Some(Box::new(PublishedAppsResult {
            configured: false,
            apps: vec![],
            quota: PublishQuotaView {
                apps: 0,
                apps_max: 0,
                bytes: 0,
                bytes_max: 0,
                snapshot_max: 0,
            },
        }));
        return Ok(value);
    }
    let service = service.ok_or("publish_unavailable")?;
    if !service.configured || service.account_id.is_empty() {
        return Err("publish_unavailable".into());
    }
    let account = &service.account_id;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "clock_unavailable")?
        .as_millis()
        .try_into()
        .map_err(|_| "clock_unavailable")?;
    let mut changed = false;
    match frame {
        ClientFrame::ScanArtifactForPublish {
            artifact_id,
            version,
            visibility,
            ttl_ms,
            ..
        } => {
            if !alive.load(Ordering::Acquire) {
                return Err("person_only".into());
            }
            let content = service.read_for_publish(&artifact_id, version)?;
            let expires = u64::checked_add(now, ttl_ms).ok_or("invalid_expiry")?;
            let (review, _, _) = service.review(
                &session,
                account,
                &content.artifact,
                &content.version,
                &content.text,
                &Default::default(),
                visibility,
                expires,
                now,
            )?;
            if !alive.load(Ordering::Acquire) {
                service.challenges.drop_session(&session);
                return Err("person_only".into());
            }
            value.publish_review = Some(Box::new(review));
        }
        ClientFrame::PublishArtifactSnapshot {
            client_request_id,
            approval_id,
            challenge_sha256,
            approve_local_paths,
            publish_redacted_copy,
            passcode,
            ..
        } => {
            value.published_app = Some(Box::new(
                service
                    .publish(
                        &client_request_id,
                        &session,
                        &approval_id,
                        &challenge_sha256,
                        passcode,
                        publish_redacted_copy,
                        approve_local_paths,
                        now,
                    )
                    .await?,
            ));
            changed = true;
        }
        ClientFrame::UnpublishArtifactSnapshot {
            client_request_id,
            snapshot_id,
            ..
        } => {
            value.published_app = Some(Box::new(
                service
                    .unpublish_request(&client_request_id, account, snapshot_id.as_str())
                    .await?,
            ));
            changed = true;
        }
        ClientFrame::ListPublishedApps { artifact_id, .. } => {
            let mut list = service.list(account)?;
            if let Some(id) = artifact_id {
                list.apps.retain(|app| app.artifact_id == id);
            }
            value.published_apps = Some(Box::new(list));
        }
        ClientFrame::UpdatePublishedAppVisibility {
            client_request_id,
            snapshot_id,
            visibility,
            passcode,
            ..
        } => {
            value.published_app = Some(Box::new(
                service
                    .visibility_request(
                        &client_request_id,
                        account,
                        snapshot_id.as_str(),
                        visibility,
                        passcode,
                    )
                    .await?,
            ));
            changed = true;
        }
        ClientFrame::OpenPublishedApp {
            client_request_id,
            snapshot_id,
            ..
        } => {
            value.published_app_open = Some(Box::new(
                service
                    .owner_link_request(&client_request_id, account, snapshot_id.as_str())
                    .await?,
            ));
        }
        _ => return Err("invalid_request".into()),
    }
    if changed && let Some(dir) = dir {
        registry::notify(&dir);
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    #[test]
    fn publish_unconfirmed_visibility_is_retryable() {
        let error = super::publication_error("visibility_unconfirmed".into());
        assert_eq!(error.reason, "visibility_unconfirmed");
        assert!(error.retryable);
    }
}
