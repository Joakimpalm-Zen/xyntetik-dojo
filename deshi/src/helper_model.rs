//! Helper model routing.
//!
//! Resolves an optional helper model endpoint from `DeshiSettings`. This module
//! intentionally adds no discovery, request routing, or module registration;
//! it only validates configuration and builds the client the helper uses.
use anyhow::{Context, Result, anyhow};
use crate::runner::RunnerClient;
use crate::settings::DeshiSettings;

/// Resolved helper model endpoint.
///
/// `Debug` deliberately omits the client so no tokens or internal URLs can
/// leak through logging.
#[derive(Clone)]
pub(crate) struct HelperModel {
    model: String,
    endpoint: String,
    same_endpoint: bool,
    client: RunnerClient,
}

impl std::fmt::Debug for HelperModel {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // Show only the model and the redacted endpoint origin; never the
        // endpoint path, the parsed URL or client credentials.
        f.debug_struct("HelperModel")
            .field("model", &self.model)
            .field(
                "endpoint",
                &crate::settings::redacted_helper_url(&self.endpoint),
            )
            .finish()
    }
}

impl HelperModel {
    /// Resolve the helper endpoint described by `settings`, or `None` when no
    /// nonempty `helper_model` is configured.
    ///
    /// `helper_api_key` is the explicit optional helper key (never the primary
    /// token). The primary client is reused when no helper URL is set or the
    /// helper URL matches the primary base URL exactly (ignoring a trailing
    /// slash); same origin with a different API path, or a different endpoint,
    /// builds a dedicated client pointed at the configured path with the
    /// primary retry config and only the explicit or non-secret default key.
    pub(crate) fn resolve(
        settings: &DeshiSettings,
        primary: &RunnerClient,
        helper_api_key: Option<&str>,
    ) -> Result<Option<Self>> {
        let model = settings
            .helper_model
            .as_deref()
            .map(str::trim)
            .filter(|model| !model.is_empty());
        let Some(model) = model else {
            return Ok(None);
        };
        if model.chars().any(|c| c.is_control()) {
            return Err(anyhow!("helper_model must not contain control characters"));
        }

        let (client, same_endpoint) = Self::resolve_client(settings, primary, helper_api_key)?;
        Ok(Some(Self {
            model: model.to_string(),
            endpoint: client.base_url().to_string(),
            same_endpoint,
            client,
        }))
    }

    /// Resolve the configured helper endpoint even before a model is selected.
    pub(crate) fn resolve_client(
        settings: &DeshiSettings,
        primary: &RunnerClient,
        helper_api_key: Option<&str>,
    ) -> Result<(RunnerClient, bool)> {
        let Some(url) = settings.helper_url.as_deref().map(str::trim).filter(|url| !url.is_empty()) else {
            return Ok((primary.clone(), true));
        };
        let validated = crate::settings::validate_helper_url(url)?;
        let helper_url = reqwest::Url::parse(&validated).context("helper_url must be a valid URL")?;
        let primary_url =
            reqwest::Url::parse(primary.base_url()).context("primary base URL must be a valid URL")?;
        if helper_url.as_str().trim_end_matches('/') == primary_url.as_str().trim_end_matches('/') {
            return Ok((primary.clone(), true));
        }
        let key = helper_api_key.map(str::trim).filter(|key| !key.is_empty()).unwrap_or("runner");
        Ok((RunnerClient::with_retry_config(validated, key, primary.retry_config()), false))
    }

    /// Helper model identifier (trimmed, nonempty).
    pub(crate) fn model(&self) -> &str {
        &self.model
    }

    /// URL of the helper endpoint actually used.
    pub(crate) fn endpoint(&self) -> &str {
        &self.endpoint
    }

    /// Whether the helper reuses the primary client's endpoint.
    pub(crate) fn same_endpoint(&self) -> bool {
        self.same_endpoint
    }

    /// The resolved client for helper requests.
    pub(crate) fn client(&self) -> &RunnerClient {
        &self.client
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn primary() -> RunnerClient {
        RunnerClient::new("http://127.0.0.1:8080/v1", "runner")
    }

    fn settings_with(model: Option<&str>, url: Option<&str>) -> DeshiSettings {
        DeshiSettings {
            helper_model: model.map(|m| m.to_string()),
            helper_url: url.map(|u| u.to_string()),
            ..Default::default()
        }
    }

    #[test]
    fn absent_config_returns_none() {
        let primary = primary();
        assert!(HelperModel::resolve(&settings_with(None, None), &primary, None).unwrap().is_none());
        assert!(HelperModel::resolve(&settings_with(Some(""), None), &primary, None).unwrap().is_none());
        assert!(HelperModel::resolve(&settings_with(Some("  "), None), &primary, None).unwrap().is_none());
        // A nonempty model with no URL still resolves to the primary endpoint.
        let helper = HelperModel::resolve(&settings_with(Some("helper-7b"), None), &primary, None)
            .unwrap()
            .unwrap();
        assert!(helper.same_endpoint());
    }

    #[test]
    fn normalized_same_endpoint_clones_primary() {
        let primary = primary();

        let exact = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:8080/v1")),
            &primary,
            None,
        ).unwrap().unwrap();
        assert!(exact.same_endpoint());
        assert_eq!(exact.endpoint(), primary.base_url());
        assert_eq!(exact.client().base_url(), primary.base_url());

        // A trailing slash is ignored.
        let trailing = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:8080/v1/")),
            &primary,
            None,
        ).unwrap().unwrap();
        assert!(trailing.same_endpoint());
        assert_eq!(trailing.endpoint(), primary.base_url());
        assert_eq!(trailing.client().base_url(), primary.base_url());
    }

    #[test]
    fn same_origin_different_path_gets_dedicated_client() {
        let primary = primary();

        let helper = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:8080/v2")),
            &primary,
            Some("helper-secret"),
        ).unwrap().unwrap();

        assert!(!helper.same_endpoint());
        assert_eq!(helper.endpoint(), "http://127.0.0.1:8080/v2");
        assert_eq!(helper.client().base_url(), "http://127.0.0.1:8080/v2");
        assert_eq!(helper.client().retry_config(), primary.retry_config());
    }

    #[test]
    fn different_host_gets_dedicated_client_and_target() {
        let primary = primary();

        let helper = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:9999/v1")),
            &primary,
            Some("helper-secret"),
        ).unwrap().unwrap();

        assert!(!helper.same_endpoint());
        assert_eq!(helper.endpoint(), "http://127.0.0.1:9999/v1");
        assert_eq!(helper.client().base_url(), "http://127.0.0.1:9999/v1");
        assert_eq!(helper.client().retry_config(), primary.retry_config());
        assert_ne!(helper.endpoint(), primary.base_url());

        let helper2 = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("https://helper.example.com/v1")),
            &primary,
            Some("helper-secret"),
        ).unwrap().unwrap();
        assert!(!helper2.same_endpoint());
        assert_eq!(helper2.endpoint(), "https://helper.example.com/v1");
        assert_eq!(helper2.client().base_url(), "https://helper.example.com/v1");
    }

    #[test]
    fn invalid_configured_url_is_rejected() {
        let primary = primary();

        // Not http/https.
        assert!(HelperModel::resolve(&settings_with(Some("helper-7b"), Some("ftp://example.com")), &primary, None).is_err());
        // Missing host.
        assert!(HelperModel::resolve(&settings_with(Some("helper-7b"), Some("https://")), &primary, None).is_err());
        // Query not allowed.
        assert!(HelperModel::resolve(&settings_with(Some("helper-7b"), Some("https://example.com/v1?key=1")), &primary, None).is_err());
        // Userinfo not allowed.
        assert!(HelperModel::resolve(&settings_with(Some("helper-7b"), Some("https://user:pw@example.com/v1")), &primary, None).is_err()); // hygiene fixture: fake URL userinfo for rejection
        // Port 0 rejected.
        assert!(HelperModel::resolve(&settings_with(Some("helper-7b"), Some("http://127.0.0.1:0/v1")), &primary, None).is_err());
    }

    #[test]
    fn invalid_primary_url_surfaces_safe_error() {
        // Bad port with credentials in the URL.
        let primary = RunnerClient::new("http://user:pw@example.com:99999", "runner"); // hygiene fixture: fake URL userinfo for rejection

        let error = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:8080/v1")),
            &primary,
            None,
        ).unwrap_err();

        assert!(
            error.to_string().contains("primary base URL must be a valid URL"),
            "unexpected error: {error}"
        );
        let rendered = format!("{error:?}");
        assert!(!rendered.contains("example.com"), "rendered: {rendered}");
        assert!(!rendered.contains("pw@example.com"), "rendered: {rendered}");
        assert!(!rendered.contains("99999"), "rendered: {rendered}");
    }

    #[test]
    fn debug_shows_model_and_redacted_origin_only() {
        let primary = primary();

        // Dedicated client, full path must not leak.
        let helper = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:9999/v2")),
            &primary,
            Some("secret-helper-key"),
        ).unwrap().unwrap();
        let rendered = format!("{helper:?}");
        assert_eq!(
            rendered,
            "HelperModel { model: \"helper-7b\", endpoint: \"http://127.0.0.1:9999\" }"
        );
        assert!(!rendered.contains("/v2"), "rendered: {rendered}");
        assert!(!rendered.contains("secret-helper-key"), "rendered: {rendered}");

        // Same-endpoint clone hides the path too.
        let helper2 = HelperModel::resolve(
            &settings_with(Some("helper-7b"), Some("http://127.0.0.1:8080/v1")),
            &primary,
            None,
        ).unwrap().unwrap();
        let rendered2 = format!("{helper2:?}");
        assert_eq!(
            rendered2,
            "HelperModel { model: \"helper-7b\", endpoint: \"http://127.0.0.1:8080\" }"
        );
        assert!(!rendered2.contains("/v1"), "rendered: {rendered2}");
    }
}
