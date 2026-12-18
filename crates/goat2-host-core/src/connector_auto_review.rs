//! Lane W2-B12: the host's tool-less classifier for connector auto review.
//!
//! It asks the host's background text-generation model (the same one-shot structured generation
//! commit messages use, outside any thread, with no tools that act, in an empty private folder)
//! for `{verdict, confidence, reason}` and validates the answer against the schema. The connector
//! layer bounds it to 3 seconds and escalates on any error, timeout, low confidence or unknown
//! verdict ([goat2_host_ports::connectors::auto_review::AutoReviewEvaluator]).

use std::path::PathBuf;
use std::sync::Arc;

use futures_util::future::BoxFuture;
use goat2_host_ports::connectors::auto_review::{
    AutoReviewClassifier, AutoReviewRequest, output_schema, prompt,
};
use serde_json::Value;

pub(crate) struct HostAutoReviewClassifier {
    providers: Arc<crate::providers::Providers>,
    settings: Arc<crate::settings::SettingsStore>,
    scratch: PathBuf,
}

impl HostAutoReviewClassifier {
    pub(crate) fn new(
        providers: Arc<crate::providers::Providers>,
        settings: Arc<crate::settings::SettingsStore>,
        data_dir: &std::path::Path,
    ) -> Self {
        Self {
            providers,
            settings,
            scratch: data_dir.join("connector-auto-review"),
        }
    }
}

impl AutoReviewClassifier for HostAutoReviewClassifier {
    fn classify(&self, req: AutoReviewRequest) -> BoxFuture<'static, Result<Value, String>> {
        let (providers, settings, scratch) = (
            self.providers.clone(),
            self.settings.clone(),
            self.scratch.clone(),
        );
        Box::pin(async move {
            if !crate::git_text::providers_ready(&providers, &settings) {
                return Err("no background model is ready".to_owned());
            }
            std::fs::create_dir_all(&scratch).map_err(|_| "no private folder".to_owned())?;
            crate::git_text::generate_git_text(
                &providers,
                &settings,
                &scratch,
                &prompt(&req),
                output_schema(),
                crate::core::instructions::extract_reasoning_effort,
                crate::git_text::valid_generated_value,
            )
            .await
            .map_err(|e| e.to_string())
        })
    }
}
