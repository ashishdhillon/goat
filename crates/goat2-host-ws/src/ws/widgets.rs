use super::*;

pub(super) async fn command(host: Arc<dyn WsHost>, tx: Tx, frame: ClientFrame, allowed: bool) {
    let req_id = match &frame {
        ClientFrame::ListHomeWidgets { req_id, .. }
        | ClientFrame::UpsertHomeWidgetSpec { req_id, .. }
        | ClientFrame::DeleteHomeWidgetSpec { req_id, .. }
        | ClientFrame::RunHomeWidgetNow { req_id, .. } => req_id.clone(),
        _ => return,
    };
    if !allowed {
        let mut refusal =
            crate::api::command_error(crate::api::Reason::NotAllowed, "person-only command");
        refusal.reason = "person_only".into();
        send(&tx, HostFrame::command_err(req_id, refusal));
        return;
    }
    let store = host
        .storage_measure_dir()
        .and_then(|dir| goat2_host_store::home_widgets::HomeWidgetStore::shared(&dir));
    let Some(store) = store else {
        let mut refusal =
            crate::api::command_error(crate::api::Reason::NotAvailable, "widgets are unavailable");
        refusal.reason = "widgets_unavailable".into();
        send(&tx, HostFrame::command_err(req_id, refusal));
        return;
    };
    let mut value = goat2_contracts::CommandValue::default();
    let result = match frame {
        ClientFrame::ListHomeWidgets { .. } => store
            .list()
            .map(|result| value.home_widgets = Some(Box::new(result))),
        ClientFrame::UpsertHomeWidgetSpec { spec, .. } => store
            .upsert(spec.clone(), true)
            .map(|()| value.home_widget_spec = Some(Box::new(spec))),
        ClientFrame::DeleteHomeWidgetSpec { spec_id, .. } => store.delete(&spec_id),
        ClientFrame::RunHomeWidgetNow { spec_id, .. } => store
            .run_now(&spec_id)
            .await
            .map(|snapshot| value.home_widget_snapshot = Some(Box::new(snapshot))),
        _ => return,
    };
    match result {
        Ok(()) => send(&tx, HostFrame::command_ok(req_id, value)),
        Err(err) => send(
            &tx,
            HostFrame::command_err(
                req_id,
                crate::api::command_error(crate::api::Reason::InvalidRequest, err.to_string()),
            ),
        ),
    }
}

pub(super) async fn feed(
    mut rx: broadcast::Receiver<goat2_contracts::HomeWidgetSnapshot>,
    tx: Tx,
    sub_id: String,
    allowed: Option<Box<dyn Fn() -> bool + Send + Sync>>,
) {
    loop {
        match rx.recv().await {
            Ok(snapshot) => {
                if allowed.as_ref().is_some_and(|check| !check()) {
                    error(
                        &tx,
                        Some(sub_id),
                        None,
                        "scope_revoked",
                        "widget access was revoked",
                    );
                    return;
                }
                send(
                    &tx,
                    HostFrame::HomeWidgetSnapshotUpdated {
                        sub_id: sub_id.clone(),
                        snapshot,
                    },
                );
                if tx.behind() {
                    break;
                }
            }
            Err(broadcast::error::RecvError::Lagged(_)) => break,
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
    tx.wait_drained().await;
    error(
        &tx,
        Some(sub_id),
        None,
        "widgets_resync",
        "widget changes were missed; list and subscribe again",
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn revoked_scope_ends_feed_without_delivering_snapshot() {
        let (raw, mut outgoing) = mpsc::unbounded_channel();
        let tx = Tx::new(raw, 8192).for_subscription();
        let (updates, rx) = broadcast::channel(4);
        updates
            .send(goat2_contracts::HomeWidgetSnapshot {
                spec_id: "test".into(),
                title: "Test".into(),
                template: goat2_contracts::HomeWidgetTemplate::MetricGrid,
                items: vec![],
                deep_link_route: String::new(),
                collected_at_ms: 1,
                stale_after_ms: 2,
                error: None,
            })
            .unwrap();
        feed(rx, tx, "sub".into(), Some(Box::new(|| false))).await;
        let frame: serde_json::Value =
            serde_json::from_str(&outgoing.try_recv().unwrap().into_text()).unwrap();
        assert_eq!(frame["type"], "error");
        assert_eq!(frame["code"], "scope_revoked");
        assert!(outgoing.try_recv().is_err());
    }

    #[tokio::test]
    async fn feed_delivers_snapshots_and_reports_lag() {
        let snapshot = goat2_contracts::HomeWidgetSnapshot {
            spec_id: "test".into(),
            title: "Test".into(),
            template: goat2_contracts::HomeWidgetTemplate::MetricGrid,
            items: vec![],
            deep_link_route: String::new(),
            collected_at_ms: 1,
            stale_after_ms: 2,
            error: None,
        };
        let (raw, mut outgoing) = mpsc::unbounded_channel();
        let tx = Tx::new(raw, 8192).for_subscription();
        let (updates, rx) = broadcast::channel(4);
        updates.send(snapshot.clone()).unwrap();
        drop(updates);
        feed(rx, tx, "sub".into(), None).await;
        let frame: serde_json::Value =
            serde_json::from_str(&outgoing.try_recv().unwrap().into_text()).unwrap();
        assert_eq!(frame["type"], "home_widget_snapshot_updated");
        assert_eq!(frame["snapshot"]["specId"], "test");

        let (raw, mut outgoing) = mpsc::unbounded_channel();
        let tx = Tx::new(raw, 8192).for_subscription();
        let (updates, rx) = broadcast::channel(1);
        updates.send(snapshot.clone()).unwrap();
        updates.send(snapshot).unwrap();
        feed(rx, tx, "sub".into(), None).await;
        let frame: serde_json::Value =
            serde_json::from_str(&outgoing.try_recv().unwrap().into_text()).unwrap();
        assert_eq!(frame["code"], "widgets_resync");
    }
}
