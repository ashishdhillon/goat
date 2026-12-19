//! The person's opt-in Phone Use guards (Settings > Devices, owner 2026-12-19): sensitive-app
//! blocking and the Android `FLAG_SECURE` privacy curtain. Both are off by default. The service keeps
//! the persisted choice and hands every change to the phone engine and the shared sidecar daemon.

use super::*;

/// Receives `(block_sensitive_apps, phone_secure_screen_curtain)` now and after every change.
pub type PhoneGuardSink = Arc<dyn Fn(bool, bool) + Send + Sync>;

/// Applies a configure request's guard choices to the config it will save.
pub(super) fn apply_guard_input(cfg: &mut PersistedDeviceConfig, input: &DeviceConfigureInput) {
    if let Some(v) = input.block_sensitive_apps {
        cfg.block_sensitive_apps = v;
    }
    if let Some(v) = input.phone_secure_screen_curtain {
        cfg.phone_secure_screen_curtain = v;
    }
}

/// The current choice and who follows it.
#[derive(Default)]
pub(super) struct PhoneGuardState {
    block_sensitive_apps: std::sync::atomic::AtomicBool,
    secure_screen_curtain: std::sync::atomic::AtomicBool,
    sinks: StdMutex<Vec<PhoneGuardSink>>,
}

impl PhoneGuardState {
    pub(super) fn new(block_sensitive_apps: bool, secure_screen_curtain: bool) -> Self {
        let state = Self::default();
        state.store(Some(block_sensitive_apps), Some(secure_screen_curtain));
        state
    }

    fn load(&self) -> (bool, bool) {
        use std::sync::atomic::Ordering::Acquire;
        (
            self.block_sensitive_apps.load(Acquire),
            self.secure_screen_curtain.load(Acquire),
        )
    }

    fn store(&self, block: Option<bool>, curtain: Option<bool>) {
        use std::sync::atomic::Ordering::Release;
        let sinks = self.sinks.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(block) = block {
            self.block_sensitive_apps.store(block, Release);
        }
        if let Some(curtain) = curtain {
            self.secure_screen_curtain.store(curtain, Release);
        }
        let (block, curtain) = self.load();
        for sink in sinks.iter() {
            sink(block, curtain);
        }
    }
}

impl DeviceService {
    /// Hands a saved config's guard choices to their followers and returns them for the state.
    pub(super) fn apply_phone_guards(&self, cfg: &PersistedDeviceConfig) -> (bool, bool) {
        self.set_block_sensitive_apps(cfg.block_sensitive_apps);
        self.set_phone_secure_screen_curtain(cfg.phone_secure_screen_curtain);
        (cfg.block_sensitive_apps, cfg.phone_secure_screen_curtain)
    }

    pub fn block_sensitive_apps(&self) -> bool {
        self.phone_guards.load().0
    }

    pub fn set_block_sensitive_apps(&self, enabled: bool) {
        self.phone_guards.store(Some(enabled), None);
        let phys = self
            .inner
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .physical_ios
            .clone();
        if let Some(phys) = phys {
            phys.set_block_sensitive_apps(enabled);
        }
    }

    /// Whether Phone Use keeps the privacy curtain on Android `FLAG_SECURE` screens (opt-in).
    pub fn phone_secure_screen_curtain(&self) -> bool {
        self.phone_guards.load().1
    }

    pub fn set_phone_secure_screen_curtain(&self, enabled: bool) {
        self.phone_guards.store(None, Some(enabled));
    }

    /// Adds a follower of the person's Phone Use guard choice; it gets the current values at once.
    pub fn attach_phone_guard_sink(&self, sink: PhoneGuardSink) {
        let mut sinks = self
            .phone_guards
            .sinks
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        let (block, curtain) = self.phone_guards.load();
        sink(block, curtain);
        sinks.push(sink);
    }

    /// Makes the phone adapter's (or shared sidecar daemon's) guard toggles follow the person.
    #[cfg(feature = "native-rust-ios")]
    pub fn follow_phone_guards(&self, toggles: Arc<goat2_phone::PhoneGuardToggles>) {
        self.attach_phone_guard_sink(Arc::new(move |block, curtain| {
            toggles.set_block_sensitive_apps(block);
            toggles.set_secure_screen_curtain(curtain);
        }));
    }
}
