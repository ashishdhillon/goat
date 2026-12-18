//! Quarantined Auto-Hub webhook import on gateway.sqlite (B-02 Stage 1).

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use goat2_contracts::WebhookIngressVerdict;
use goat2_contracts::public_webhook::{SealedWebhookSecret, WebhookEdgeAck};

use super::*;
use crate::gateway::edge::edge_ack_for;
use crate::gateway::store::{GatewayStoreError, MAX_PENDING_WEBHOOK_BYTES};
use crate::gateway::webhooks::{
    GITHUB_REPLAY_RETENTION_SECS, InboundWebhookRequest, WebhookEndpoint, WebhookGatewayError,
    WebhookIngressGateway, compute_github_signature,
};

const START_MS: u64 = 1_764_624_000_000;

fn clock(now: &Arc<AtomicU64>) -> crate::gateway::share_links::ClockFn {
    let now = Arc::clone(now);
    Arc::new(move || now.load(Ordering::SeqCst))
}

fn github_request(id: &str, secret: &WebhookSecret, delivery: &str) -> InboundWebhookRequest {
    let body = format!(r#"{{"delivery":"{delivery}"}}"#).into_bytes();
    let mut headers = BTreeMap::new();
    headers.insert(
        "X-Hub-Signature-256".to_owned(),
        compute_github_signature(secret, &body),
    );
    headers.insert("X-GitHub-Delivery".to_owned(), delivery.to_owned());
    InboundWebhookRequest::new(id, headers, body)
}

fn sealed() -> SealedWebhookSecret {
    SealedWebhookSecret {
        recipient_node_id: "node-b".into(),
        ephemeral_public: "eph".into(),
        nonce: "nonce".into(),
        ciphertext: "ct".into(),
    }
}

fn import_of(snapshot: &WebhookGatewaySnapshot) -> StagedWebhookImport {
    StagedWebhookImport {
        config: snapshot.endpoint.config.clone(),
        scheme: snapshot.endpoint.scheme,
        timestamp_in_signed_payload: snapshot.endpoint.timestamp_in_signed_payload,
        sealed_secret: sealed(),
        replay_nonces: snapshot.replay_nonces.clone(),
        outbox: snapshot.outbox.clone(),
    }
}

/// Source A accepts a GitHub delivery (pending in its outbox), snapshots, and target B stages, activates and
/// promotes it. Staged rows stay invisible to the outbox consumer and to ingress until activation; the 72h
/// GitHub replay key travels, so B answers a replay 71h later with 409 (Duplicate).
#[test]
fn staged_transfer_is_quarantined_until_activation_and_keeps_72h_replay() {
    let dir = tempfile::tempdir().unwrap();
    let now = Arc::new(AtomicU64::new(START_MS));
    let a_store = Arc::new(GatewayStore::open(dir.path().join("a/gateway.sqlite")).unwrap());
    let b_store = Arc::new(GatewayStore::open(dir.path().join("b/gateway.sqlite")).unwrap());
    let a = WebhookIngressGateway::with_store(clock(&now), a_store.clone()).unwrap();
    let secret = WebhookSecret::new(b"transfer-secret".to_vec()).unwrap();
    a.register_endpoint(WebhookEndpoint::github("wh-gh", secret.clone()))
        .unwrap();
    let req = github_request("wh-gh", &secret, "gh-dlv-1");
    assert_eq!(
        a.verify_delivery(&req).unwrap().verdict,
        WebhookIngressVerdict::Accepted
    );

    let snapshot = a_store
        .snapshot_webhook("wh-gh", now.load(Ordering::SeqCst))
        .unwrap()
        .expect("snapshot");
    assert_eq!(snapshot.outbox.len(), 1);
    assert!(
        snapshot
            .replay_nonces
            .iter()
            .all(|(_, exp)| *exp >= START_MS + GITHUB_REPLAY_RETENTION_SECS * 1000),
        "GitHub nonces keep their 72h expiry"
    );
    assert_eq!(
        snapshot.replay_nonces.len(),
        2,
        "signature and delivery-id keys"
    );

    let b = WebhookIngressGateway::with_store(clock(&now), b_store.clone()).unwrap();
    b_store
        .stage_webhook_transfer("t1", &import_of(&snapshot), START_MS)
        .unwrap();
    // Quarantine: nothing live, nothing the 1 s consumer can read, ingress still 404.
    assert!(b_store.pending_webhooks(64).unwrap().is_empty());
    assert!(b_store.load_webhook_endpoint("wh-gh").unwrap().is_none());
    assert_eq!(
        b.verify_delivery(&req).unwrap_err(),
        WebhookGatewayError::UnknownEndpoint
    );
    assert_eq!(b_store.staged_webhook_transfer_ids().unwrap(), vec!["t1"]);
    let staged = b_store.staged_webhook_transfer("t1").unwrap();
    assert_eq!(staged.len(), 1);
    assert_eq!(staged[0].outbox.len(), 1);
    assert_eq!(staged[0].replay_nonces, snapshot.replay_nonces);
    assert_eq!(staged[0].sealed_secret, sealed());

    // Step 1: endpoint + nonces together. The staged outbox row is still invisible.
    b_store
        .activate_staged_webhook("t1", "wh-gh", &secret)
        .unwrap();
    b_store
        .activate_staged_webhook("t1", "wh-gh", &secret)
        .expect("activation is idempotent");
    assert!(b_store.pending_webhooks(64).unwrap().is_empty());

    // 71h later the transferred replay key still refuses the same GitHub delivery on B (lazy endpoint load).
    now.fetch_add(
        (GITHUB_REPLAY_RETENTION_SECS - 3_600) * 1000,
        Ordering::SeqCst,
    );
    let replay = b.verify_delivery(&req);
    assert_eq!(edge_ack_for(&replay), WebhookEdgeAck::Duplicate);
    assert_eq!(WebhookEdgeAck::Duplicate.http_status(), 409);

    // Step 3: one transaction moves the outbox and clears quarantine.
    assert_eq!(b_store.promote_webhook_outbox_staging("t1").unwrap(), 1);
    let pending = b_store.pending_webhooks(64).unwrap();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].delivery_id, snapshot.outbox[0].delivery_id);
    assert_eq!(pending[0].body, snapshot.outbox[0].body);
    assert!(b_store.staged_webhook_transfer_ids().unwrap().is_empty());
    assert_eq!(b_store.promote_webhook_outbox_staging("t1").unwrap(), 0);

    // A fresh delivery is accepted on B with the transferred secret.
    let fresh = github_request("wh-gh", &secret, "gh-dlv-2");
    assert_eq!(
        edge_ack_for(&b.verify_delivery(&fresh)),
        WebhookEdgeAck::Stored
    );

    // The source retires its copy: endpoint, nonces and outbox rows go.
    a_store.retire_transferred_webhook("wh-gh").unwrap();
    assert!(a_store.load_webhook_endpoint("wh-gh").unwrap().is_none());
    assert!(a_store.pending_webhooks(64).unwrap().is_empty());
    assert!(
        a_store
            .load_live_replay_nonces_for("wh-gh", now.load(Ordering::SeqCst))
            .unwrap()
            .is_empty()
    );
}

#[test]
fn discard_rolls_back_every_staged_row_and_leaves_live_tables() {
    let dir = tempfile::tempdir().unwrap();
    let now = Arc::new(AtomicU64::new(START_MS));
    let a_store = Arc::new(GatewayStore::open(dir.path().join("a.sqlite")).unwrap());
    let b_store = Arc::new(GatewayStore::open(dir.path().join("b.sqlite")).unwrap());
    let a = WebhookIngressGateway::with_store(clock(&now), a_store.clone()).unwrap();
    let secret = WebhookSecret::new(b"s".to_vec()).unwrap();
    a.register_endpoint(WebhookEndpoint::github("wh-1", secret.clone()))
        .unwrap();
    a.verify_delivery(&github_request("wh-1", &secret, "d-1"))
        .unwrap();
    let snapshot = a_store.snapshot_webhook("wh-1", START_MS).unwrap().unwrap();
    b_store
        .stage_webhook_transfer("t-rollback", &import_of(&snapshot), START_MS)
        .unwrap();
    b_store
        .discard_staged_webhook_transfer("t-rollback")
        .unwrap();
    assert!(b_store.staged_webhook_transfer_ids().unwrap().is_empty());
    assert!(
        b_store
            .staged_webhook_transfer("t-rollback")
            .unwrap()
            .is_empty()
    );
    assert!(b_store.pending_webhooks(64).unwrap().is_empty());
    assert!(b_store.load_webhook_endpoint("wh-1").unwrap().is_none());
    // The source is untouched by a target rollback.
    assert_eq!(a_store.pending_webhooks(64).unwrap().len(), 1);
}

#[test]
fn staging_refuses_a_webhook_already_live_on_the_target() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(GatewayStore::open(dir.path().join("g.sqlite")).unwrap());
    let now = Arc::new(AtomicU64::new(START_MS));
    let gw = WebhookIngressGateway::with_store(clock(&now), store.clone()).unwrap();
    let secret = WebhookSecret::new(b"s".to_vec()).unwrap();
    gw.register_endpoint(WebhookEndpoint::github("wh-live", secret))
        .unwrap();
    let snapshot = store
        .snapshot_webhook("wh-live", START_MS)
        .unwrap()
        .unwrap();
    assert!(matches!(
        store.stage_webhook_transfer("t", &import_of(&snapshot), START_MS),
        Err(GatewayStoreError::CorruptData(_))
    ));
    assert!(store.staged_webhook_transfer_ids().unwrap().is_empty());
}

#[test]
fn full_outbox_is_its_own_retryable_error() {
    let dir = tempfile::tempdir().unwrap();
    let store = GatewayStore::open(dir.path().join("g.sqlite")).unwrap();
    let big = PendingWebhook {
        delivery_id: "d-big".into(),
        webhook_id: "wh".into(),
        body: vec![0u8; MAX_PENDING_WEBHOOK_BYTES as usize + 1],
        headers: BTreeMap::new(),
        path: String::new(),
        query: String::new(),
        received_at_ms: START_MS,
    };
    let err = store
        .enqueue_webhook(&big, &[], START_MS + 1, START_MS)
        .unwrap_err();
    assert_eq!(err, GatewayStoreError::OutboxFull);
    assert_eq!(err.kind(), "outbox_full");
    let result = Err(WebhookGatewayError::Storage(err.kind()));
    assert_eq!(edge_ack_for(&result), WebhookEdgeAck::Rejected(503));
    assert_eq!(
        crate::gateway::edge::edge_error_code(&result),
        Some("outbox_full")
    );
}

/// A second gateway over the same store (the isolated listener) serves an endpoint the first registered, and
/// stops serving it once the first removes it.
#[test]
fn second_gateway_follows_the_shared_store() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(GatewayStore::open(dir.path().join("g.sqlite")).unwrap());
    let now = Arc::new(AtomicU64::new(START_MS));
    let main = WebhookIngressGateway::with_store(clock(&now), store.clone()).unwrap();
    let isolated = WebhookIngressGateway::with_store(clock(&now), store.clone()).unwrap();
    let secret = WebhookSecret::new(b"shared".to_vec()).unwrap();
    main.register_endpoint(WebhookEndpoint::github("wh-s", secret.clone()))
        .unwrap();
    let first = github_request("wh-s", &secret, "s-1");
    assert_eq!(
        isolated.verify_delivery(&first).unwrap().verdict,
        WebhookIngressVerdict::Accepted
    );
    // The durable replay claim is shared: the main gateway refuses the same delivery.
    assert_eq!(
        main.verify_delivery(&first).unwrap().verdict,
        WebhookIngressVerdict::RejectedReplay
    );
    main.set_held("wh-s", true).unwrap();
    assert!(isolated.sync_endpoint_from_store("wh-s").unwrap());
    assert_eq!(
        isolated
            .verify_delivery(&github_request("wh-s", &secret, "s-2"))
            .unwrap()
            .verdict,
        WebhookIngressVerdict::RejectedHold
    );
    main.remove_endpoint("wh-s").unwrap();
    assert!(!isolated.sync_endpoint_from_store("wh-s").unwrap());
    assert_eq!(
        isolated
            .verify_delivery(&github_request("wh-s", &secret, "s-3"))
            .unwrap_err(),
        WebhookGatewayError::UnknownEndpoint
    );
}
