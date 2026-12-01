//! Egress policy: which endpoints and models a [`Client`](crate::Client) may
//! send requests to.
//!
//! An [`EgressPolicy`] is a data-only IR, loadable from JSON or TrongoScript.
//! The client checks it before every request it dispatches (completions,
//! streams and model listings) and fails with
//! [`CosmosError::EgressDenied`](crate::CosmosError::EgressDenied) when the
//! policy says no. Nothing is sent on a denial.
//!
//! The default mode is [`EgressMode::Enabled`], which allows everything, so a
//! client with no policy behaves exactly as before.
//!
//! In [`EgressMode::Allowlist`] mode a request must pass every check, in this
//! order:
//!
//! 1. its route is not listed in `deny_routes`;
//! 2. the provider's base URL, normalized by [`normalize_base_url`], is in
//!    `base_urls` (also normalized). A provider that does not report a base
//!    URL is denied;
//! 3. when the request names a model, the model is in `models`.
//!
//! An empty list allows nothing: allowlist mode fails closed.
//!
//! Tools that reach the network check the same policy with their own routes:
//! [`EgressRoute::Search`] for a web search provider and
//! [`EgressRoute::Fetch`] for a fetched page, checked against the page's
//! origin. The client itself never sends those routes.
//!
//! Media generation jobs (the [`media`](crate::media) module) use two more:
//! [`EgressRoute::Media`] for submitting, polling and cancelling a job,
//! checked against the media provider's API root and the model, and
//! [`EgressRoute::MediaDownload`] for fetching a finished asset, checked
//! against the asset URL's origin like [`EgressRoute::Fetch`]. Use
//! [`url_origin`] to compute an origin.
//!
//! # Examples
//!
//! ```
//! use cosmos_llm::egress::{EgressDenial, EgressPolicy, EgressRoute};
//!
//! let policy = EgressPolicy::allowlist()
//!     .allow_base_url("https://api.example.com/v1")
//!     .allow_model("gpt-4o");
//!
//! assert!(policy
//!     .check(EgressRoute::Completion, Some("https://api.example.com/v1/?x=1#a"), Some("gpt-4o"))
//!     .is_ok());
//! assert_eq!(
//!     policy.check(EgressRoute::Completion, Some("https://api.example.com/v1"), Some("o3")),
//!     Err(EgressDenial::ModelNotAllowed { model: "o3".into() }),
//! );
//! ```

use std::fmt;

use serde::{Deserialize, Serialize};

/// Whether requests may leave the process, and under what constraints.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum EgressMode {
    /// Every request is allowed. The default.
    #[default]
    Enabled,
    /// Every request is denied.
    Disabled,
    /// Only requests matching the policy's lists are allowed.
    Allowlist,
}

/// The kind of request being checked.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum EgressRoute {
    /// A non-streaming completion.
    Completion,
    /// A streaming completion.
    Stream,
    /// Listing or describing the provider's models.
    Models,
    /// A web search through a search provider, made by a tool. The base URL
    /// checked is the search provider's API root.
    Search,
    /// A page fetched by a tool. The base URL checked is the page's origin
    /// (`scheme://host[:port]`), so allowlist an origin to allow its pages.
    Fetch,
    /// Submitting, polling or cancelling a media generation job. The base
    /// URL checked is the media provider's API root, and the model is the
    /// one requested.
    Media,
    /// Downloading a finished media asset. The base URL checked is the asset
    /// URL's origin, as for [`EgressRoute::Fetch`]: assets are often served
    /// from a CDN, not the provider's API root.
    MediaDownload,
    /// A typed-field extraction request
    /// ([`Client::extract`](crate::Client::extract)). The base URL checked
    /// is the provider's API root, and the model is the one requested.
    Extraction,
}

impl fmt::Display for EgressRoute {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Completion => "completion",
            Self::Stream => "stream",
            Self::Models => "models",
            Self::Search => "search",
            Self::Fetch => "fetch",
            Self::Media => "media",
            Self::MediaDownload => "media_download",
            Self::Extraction => "extraction",
        })
    }
}

/// Why a request was denied. Carried by
/// [`CosmosError::EgressDenied`](crate::CosmosError::EgressDenied).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum EgressDenial {
    /// The policy's mode is [`EgressMode::Disabled`].
    Disabled,
    /// The route is listed in `deny_routes`.
    RouteDenied {
        /// The denied route.
        route: EgressRoute,
    },
    /// The provider did not report a base URL, so it cannot be allowlisted.
    BaseUrlUnknown,
    /// The normalized base URL is not in `base_urls`.
    BaseUrlNotAllowed {
        /// The normalized base URL.
        base_url: String,
    },
    /// The model is not in `models`.
    ModelNotAllowed {
        /// The requested model.
        model: String,
    },
}

impl fmt::Display for EgressDenial {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Disabled => f.write_str("egress is disabled"),
            Self::RouteDenied { route } => write!(f, "route {route} is denied"),
            Self::BaseUrlUnknown => f.write_str("provider base URL is unknown"),
            Self::BaseUrlNotAllowed { base_url } => {
                write!(f, "base URL {base_url} is not allowlisted")
            }
            Self::ModelNotAllowed { model } => write!(f, "model {model} is not allowlisted"),
        }
    }
}

/// Which requests a client may send. See the [module docs](self).
///
/// Serde shape (every field optional):
///
/// ```json
/// {"mode": "allowlist", "base_urls": ["https://api.openai.com/v1"],
///  "models": ["gpt-4o"], "deny_routes": ["models"]}
/// ```
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct EgressPolicy {
    /// The mode. Defaults to [`EgressMode::Enabled`].
    #[serde(default)]
    pub mode: EgressMode,
    /// Allowed base URLs (allowlist mode). Compared after
    /// [`normalize_base_url`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub base_urls: Vec<String>,
    /// Allowed model ids (allowlist mode). Compared after trimming.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<String>,
    /// Routes denied outright (allowlist mode).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub deny_routes: Vec<EgressRoute>,
}

impl EgressPolicy {
    /// A policy that allows everything. Same as [`EgressPolicy::default`].
    pub fn enabled() -> Self {
        Self::default()
    }

    /// A policy that denies everything.
    pub fn disabled() -> Self {
        Self {
            mode: EgressMode::Disabled,
            ..Self::default()
        }
    }

    /// An allowlist policy with empty lists, which denies everything until
    /// base URLs and models are added.
    pub fn allowlist() -> Self {
        Self {
            mode: EgressMode::Allowlist,
            ..Self::default()
        }
    }

    /// Adds an allowed base URL (builder pattern).
    #[must_use]
    pub fn allow_base_url(mut self, url: impl Into<String>) -> Self {
        self.base_urls.push(url.into());
        self
    }

    /// Adds an allowed model (builder pattern).
    #[must_use]
    pub fn allow_model(mut self, model: impl Into<String>) -> Self {
        self.models.push(model.into());
        self
    }

    /// Denies a route outright (builder pattern).
    #[must_use]
    pub fn deny_route(mut self, route: EgressRoute) -> Self {
        self.deny_routes.push(route);
        self
    }

    /// Decides whether a request may be sent.
    ///
    /// `base_url` is the provider's API root, if it reports one. `model` is
    /// the requested model, or `None` for requests that name none (model
    /// listings).
    ///
    /// # Errors
    ///
    /// The first [`EgressDenial`] that applies.
    pub fn check(
        &self,
        route: EgressRoute,
        base_url: Option<&str>,
        model: Option<&str>,
    ) -> Result<(), EgressDenial> {
        match self.mode {
            EgressMode::Enabled => return Ok(()),
            EgressMode::Disabled => return Err(EgressDenial::Disabled),
            EgressMode::Allowlist => {}
        }
        if self.deny_routes.contains(&route) {
            return Err(EgressDenial::RouteDenied { route });
        }
        let Some(base_url) = base_url else {
            return Err(EgressDenial::BaseUrlUnknown);
        };
        let normalized = normalize_base_url(base_url);
        if !self
            .base_urls
            .iter()
            .any(|allowed| normalize_base_url(allowed) == normalized)
        {
            return Err(EgressDenial::BaseUrlNotAllowed {
                base_url: normalized,
            });
        }
        if let Some(model) = model {
            let model = model.trim();
            if !self.models.iter().any(|m| m.trim() == model) {
                return Err(EgressDenial::ModelNotAllowed {
                    model: model.to_owned(),
                });
            }
        }
        Ok(())
    }
}

/// Normalizes a base URL for comparison.
///
/// Trims whitespace, strips any `#fragment` and `?query`, strips trailing
/// slashes, and lowercases the scheme and host. The path keeps its case.
///
/// # Examples
///
/// ```
/// use cosmos_llm::egress::normalize_base_url;
///
/// assert_eq!(
///     normalize_base_url("HTTPS://API.Example.com/v1/?x=1#a"),
///     "https://api.example.com/v1",
/// );
/// ```
pub fn normalize_base_url(url: &str) -> String {
    let mut s = url.trim();
    if let Some(i) = s.find('#') {
        s = &s[..i];
    }
    if let Some(i) = s.find('?') {
        s = &s[..i];
    }
    let s = s.trim_end_matches('/');
    // Lowercase "scheme://authority", leave the path alone.
    let authority_start = s.find("://").map_or(0, |i| i + 3);
    let path_start = s[authority_start..]
        .find('/')
        .map_or(s.len(), |i| authority_start + i);
    let mut out = s[..path_start].to_ascii_lowercase();
    out.push_str(&s[path_start..]);
    out
}

/// The origin of `url`, `scheme://host[:port]`, lowercased, with a default
/// port left out. `None` when `url` does not parse or has no host.
///
/// This is the base URL to check for [`EgressRoute::Fetch`] and
/// [`EgressRoute::MediaDownload`].
///
/// # Examples
///
/// ```
/// use cosmos_llm::egress::url_origin;
///
/// assert_eq!(
///     url_origin("HTTPS://Cdn.Example.com:443/v/1.mp4?sig=x").as_deref(),
///     Some("https://cdn.example.com"),
/// );
/// assert_eq!(url_origin("http://127.0.0.1:8080/a").as_deref(), Some("http://127.0.0.1:8080"));
/// assert_eq!(url_origin("not a url"), None);
/// ```
pub fn url_origin(url: &str) -> Option<String> {
    let parsed = reqwest::Url::parse(url.trim()).ok()?;
    parsed.host_str()?;
    Some(parsed.origin().ascii_serialization())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_allows_everything() {
        let p = EgressPolicy::default();
        assert_eq!(p.mode, EgressMode::Enabled);
        assert!(p.check(EgressRoute::Completion, None, Some("any")).is_ok());
    }

    #[test]
    fn disabled_denies_everything() {
        let p = EgressPolicy::disabled();
        assert_eq!(
            p.check(EgressRoute::Models, Some("https://x"), None),
            Err(EgressDenial::Disabled)
        );
    }

    #[test]
    fn normalized_url_matches_allowlist() {
        let p = EgressPolicy::allowlist()
            .allow_base_url("https://api.example.com/v1")
            .allow_model("m");
        assert!(p
            .check(
                EgressRoute::Completion,
                Some("https://api.example.com/v1/?x=1#a"),
                Some("m")
            )
            .is_ok());
        // And the other way round: a messy allowlist entry matches a clean URL.
        let p = EgressPolicy::allowlist().allow_base_url("https://api.example.com/v1/#frag");
        assert!(p
            .check(
                EgressRoute::Models,
                Some("https://api.example.com/v1"),
                None
            )
            .is_ok());
    }

    #[test]
    fn allowlist_denials_are_typed() {
        let p = EgressPolicy::allowlist()
            .allow_base_url("https://api.example.com/v1")
            .allow_model("m")
            .deny_route(EgressRoute::Models);
        assert_eq!(
            p.check(
                EgressRoute::Models,
                Some("https://api.example.com/v1"),
                None
            ),
            Err(EgressDenial::RouteDenied {
                route: EgressRoute::Models
            })
        );
        assert_eq!(
            p.check(EgressRoute::Completion, None, Some("m")),
            Err(EgressDenial::BaseUrlUnknown)
        );
        assert_eq!(
            p.check(
                EgressRoute::Stream,
                Some("https://evil.example/v1/"),
                Some("m")
            ),
            Err(EgressDenial::BaseUrlNotAllowed {
                base_url: "https://evil.example/v1".into()
            })
        );
        // A different path is a different endpoint.
        assert!(p
            .check(
                EgressRoute::Completion,
                Some("https://api.example.com/v2"),
                Some("m")
            )
            .is_err());
    }

    #[test]
    fn empty_allowlist_fails_closed() {
        let p = EgressPolicy::allowlist();
        assert!(p
            .check(EgressRoute::Completion, Some("https://a"), Some("m"))
            .is_err());
        let p = EgressPolicy::allowlist().allow_base_url("https://a");
        assert_eq!(
            p.check(EgressRoute::Completion, Some("https://a"), Some("m")),
            Err(EgressDenial::ModelNotAllowed { model: "m".into() })
        );
    }

    #[test]
    fn normalize_keeps_path_case_and_handles_bare_hosts() {
        assert_eq!(
            normalize_base_url("http://Host:8080/V1/"),
            "http://host:8080/V1"
        );
        assert_eq!(normalize_base_url("  https://a.b  "), "https://a.b");
        assert_eq!(normalize_base_url("https://a.b///"), "https://a.b");
    }

    #[test]
    fn tool_routes_are_checked_like_any_other() {
        let p = EgressPolicy::allowlist()
            .allow_base_url("https://api.tavily.com")
            .deny_route(EgressRoute::Fetch);
        assert!(p
            .check(EgressRoute::Search, Some("https://api.tavily.com/"), None)
            .is_ok());
        assert_eq!(
            p.check(EgressRoute::Fetch, Some("https://api.tavily.com"), None),
            Err(EgressDenial::RouteDenied {
                route: EgressRoute::Fetch
            })
        );
        assert_eq!(EgressRoute::Search.to_string(), "search");
        assert_eq!(EgressRoute::MediaDownload.to_string(), "media_download");
        assert_eq!(
            serde_json::to_value(EgressRoute::MediaDownload).unwrap(),
            serde_json::json!("media_download")
        );
        assert_eq!(
            serde_json::to_value(EgressRoute::Fetch).unwrap(),
            serde_json::json!("fetch")
        );
    }

    #[test]
    fn serde_shape() {
        let p: EgressPolicy = serde_json::from_str(
            r#"{"mode":"allowlist","base_urls":["https://a"],"deny_routes":["stream"]}"#,
        )
        .unwrap();
        assert_eq!(p.mode, EgressMode::Allowlist);
        assert_eq!(p.deny_routes, vec![EgressRoute::Stream]);
        let empty: EgressPolicy = serde_json::from_str("{}").unwrap();
        assert_eq!(empty, EgressPolicy::default());
        assert_eq!(
            serde_json::to_value(EgressDenial::BaseUrlUnknown).unwrap(),
            serde_json::json!({"type": "base_url_unknown"})
        );
    }
}
