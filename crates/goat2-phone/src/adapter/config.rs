//! [`Goat2PhoneConfig`]: what a [`super::Goat2PhoneAdapter`] is built from.

use super::*;

/// Configuration for [`Goat2PhoneAdapter`].
#[derive(Default)]
pub struct Goat2PhoneConfig {
    pub sidecar: SidecarConfig,
    pub pixel_guard: PixelGuard,
    pub policy_guard: Option<Arc<dyn PolicyGuard>>,
    pub secret_provider: Option<Arc<dyn SecretProvider>>,
    pub privacy_curtain: Option<Arc<PrivacyCurtainGate>>,
}

impl fmt::Debug for Goat2PhoneConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Goat2PhoneConfig")
            .field("sidecar", &self.sidecar)
            .field(
                "policy_guard",
                &self.policy_guard.as_ref().map(|g| g.profile_name()),
            )
            .field(
                "secret_provider",
                &self.secret_provider.as_ref().map(|p| p.provider_id()),
            )
            .finish()
    }
}
