//! Keeps the engine in step with the host's device service: pause, control-disabled, shutdown and
//! resume transitions, and the person's Phone Use guard choices (Settings > Devices).

use serde_json::{Value, json};

use super::Goat2PhoneEngine;

impl Goat2PhoneEngine {
    /// Propagates a host-side device pause by revoking control and pausing `device_id`.
    ///
    /// Never triggers unsolicited sidecar provisioning or spawning when no sidecar is active.
    pub async fn sync_device_paused(&self, device_id: &str) {
        if !self.adapter.has_local_device(device_id).await
            && !self.adapter.has_active_sidecar().await
        {
            return;
        }
        let _ = self.adapter.revoke_control(device_id).await;
        let _ = self.adapter.pause(device_id).await;
    }

    /// Propagates a host-side read-only / control-disabled toggle by revoking control.
    ///
    /// Never triggers unsolicited sidecar provisioning or spawning when no sidecar is active.
    pub async fn sync_device_control_disabled(&self, device_id: &str) {
        if !self.adapter.has_local_device(device_id).await
            && !self.adapter.has_active_sidecar().await
        {
            return;
        }
        let _ = self.adapter.revoke_control(device_id).await;
    }

    /// Propagates host device-support disable or shutdown by emergency-stopping all devices.
    pub async fn sync_host_disabled_or_shutdown(&self) {
        let _ = self.adapter.emergency_stop_all().await;
    }

    /// Propagates a host-side device resume by clearing pause/curtain state for `device_id`
    /// without starting an unsolicited sidecar when none is active.
    pub async fn sync_device_resumed(&self, device_id: &str) {
        let _ = self.adapter.resume_device_best_effort(device_id).await;
    }

    /// Propagates a host-side global emergency-stop resume across all managed phone devices.
    pub async fn sync_resume_all(&self) -> Value {
        match self.adapter.resume_all().await {
            Ok(resumed_devices) => json!({
                "resumed": true,
                "resumedDevices": resumed_devices,
            }),
            Err(err) => {
                tracing::warn!(
                    error = %err,
                    "phone resume_all completed with partial failure"
                );
                json!({
                    "resumed": false,
                })
            }
        }
    }

    /// The person's Phone Use guard choices this engine's adapter and sidecar follow.
    pub fn guard_toggles(&self) -> std::sync::Arc<goat2_phone::PhoneGuardToggles> {
        self.adapter.guard_toggles()
    }

    /// Receives `(blockSensitiveApps, phoneSecureScreenCurtain)` from the device service.
    pub(super) fn guard_toggles_sink(&self) -> super::super::PhoneGuardSink {
        let toggles = self.guard_toggles();
        std::sync::Arc::new(move |block_sensitive_apps, secure_screen_curtain| {
            toggles.set_block_sensitive_apps(block_sensitive_apps);
            toggles.set_secure_screen_curtain(secure_screen_curtain);
        })
    }
}
