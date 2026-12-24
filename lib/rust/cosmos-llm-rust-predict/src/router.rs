//! One [`LanguageModel`] over several, chosen by a prefix on the model id.

use std::sync::Arc;

use futures_util::future::BoxFuture;

use cosmos_llm_adapter::Message;

use crate::error::PredictError;
use crate::model::{CallOptions, Completion, LanguageModel};

/// Where a prefix leads.
#[derive(Clone)]
enum Target {
    Model {
        model: Arc<dyn LanguageModel>,
        /// Keys of [`CallOptions::extra`] this backend must not be sent.
        without: Vec<String>,
    },
    /// Known, but not usable here; the text says why and what to do.
    Unavailable(String),
}

/// Sends each call to a backend named by the model id's prefix.
///
/// `claude:opus` goes to the backend routed as `claude`, which is asked for
/// `opus`. An id with no routed prefix goes to the default backend as it is,
/// so ids that contain colons of their own (`llama3:8b`,
/// `openai/gpt-5:online`) keep working.
///
/// Replies are cached under the backend that gave them
/// ([`LanguageModel::identity_for`]), not under the router: putting a router
/// in front of a model leaves its cached replies valid, and moving a prefix
/// to another backend does not serve the old one's.
///
/// # Examples
///
/// ```
/// use std::sync::Arc;
/// use cosmos_llm_adapter::Message;
/// use cosmos_llm_predict::{CallOptions, Completion, LanguageModel, PredictError, Router};
/// use futures_util::future::BoxFuture;
///
/// /// Replies with its name and the model it was asked for.
/// struct Named(&'static str);
///
/// impl LanguageModel for Named {
///     fn complete<'a>(&'a self, _: &'a [Message], options: &'a CallOptions)
///         -> BoxFuture<'a, Result<Completion, PredictError>>
///     {
///         let text = format!("{} {}", self.0, options.model.clone().unwrap_or_default());
///         Box::pin(async move { Ok(Completion { text, ..Completion::default() }) })
///     }
///     fn identity(&self) -> String { self.0.to_owned() }
/// }
///
/// # tokio_test::block_on(async {
/// let router = Router::new()
///     .fallback(Arc::new(Named("hosted")))
///     .route("local", Arc::new(Named("llama")))
///     .unavailable("openai", "set OPENAI_API_KEY");
/// let ask = |id: &str| CallOptions { model: Some(id.into()), ..CallOptions::default() };
///
/// assert_eq!(router.complete(&[], &ask("local:8b")).await.unwrap().text, "llama 8b");
/// assert_eq!(router.complete(&[], &ask("a/b:free")).await.unwrap().text, "hosted a/b:free");
/// assert!(router.complete(&[], &ask("openai:x")).await.is_err());
/// # })
/// ```
#[derive(Clone, Default)]
pub struct Router {
    routes: Vec<(String, Target)>,
    fallback: Option<Target>,
}

impl Router {
    /// A router with no routes. Every call fails until one is added.
    pub fn new() -> Self {
        Self::default()
    }

    /// Sends `<prefix>:<model>` to `model`. Replaces an earlier route for
    /// the same prefix.
    #[must_use]
    pub fn route(self, prefix: impl Into<String>, model: Arc<dyn LanguageModel>) -> Self {
        self.route_without(prefix, model, [])
    }

    /// As [`route`](Self::route), dropping these [`CallOptions::extra`] keys
    /// first: request fields that another backend understands and this one
    /// would reject.
    #[must_use]
    pub fn route_without<'k>(
        self,
        prefix: impl Into<String>,
        model: Arc<dyn LanguageModel>,
        keys: impl IntoIterator<Item = &'k str>,
    ) -> Self {
        let without = keys.into_iter().map(str::to_owned).collect();
        self.set(prefix.into(), Target::Model { model, without })
    }

    /// Fails `<prefix>:<model>` with `reason` instead of letting the
    /// fallback see an id it does not know.
    #[must_use]
    pub fn unavailable(self, prefix: impl Into<String>, reason: impl Into<String>) -> Self {
        self.set(prefix.into(), Target::Unavailable(reason.into()))
    }

    /// Sends every id without a routed prefix to `model`.
    #[must_use]
    pub fn fallback(mut self, model: Arc<dyn LanguageModel>) -> Self {
        self.fallback = Some(Target::Model {
            model,
            without: Vec::new(),
        });
        self
    }

    /// Fails every id without a routed prefix with `reason`.
    #[must_use]
    pub fn fallback_unavailable(mut self, reason: impl Into<String>) -> Self {
        self.fallback = Some(Target::Unavailable(reason.into()));
        self
    }

    /// The routed prefixes, in the order they were added.
    pub fn prefixes(&self) -> impl Iterator<Item = &str> {
        self.routes.iter().map(|(prefix, _)| prefix.as_str())
    }

    fn set(mut self, prefix: String, target: Target) -> Self {
        match self.routes.iter_mut().find(|(p, _)| *p == prefix) {
            Some((_, old)) => *old = target,
            None => self.routes.push((prefix, target)),
        }
        self
    }

    /// The backend for these options, and the options as it gets them.
    fn resolve(
        &self,
        options: &CallOptions,
    ) -> Result<(&Arc<dyn LanguageModel>, CallOptions), PredictError> {
        let id = options.model.as_deref().unwrap_or_default();
        let routed = id.split_once(':').and_then(|(prefix, name)| {
            let (_, target) = self.routes.iter().find(|(p, _)| p == prefix)?;
            Some((target, name))
        });
        let mut sent = options.clone();
        let target = match routed {
            Some((target, name)) => {
                // An empty name leaves the choice to the backend.
                sent.model = Some(name.to_owned()).filter(|n| !n.is_empty());
                target
            }
            None => self.fallback.as_ref().ok_or_else(|| {
                PredictError::Config(format!(
                    "no backend for model {id:?} (routed prefixes: {})",
                    self.prefixes().collect::<Vec<_>>().join(", ")
                ))
            })?,
        };
        match target {
            Target::Model { model, without } => {
                // Rebuilt rather than removed from: `Map::remove` reorders
                // when `serde_json/preserve_order` is on.
                if !without.is_empty() {
                    sent.extra = sent
                        .extra
                        .into_iter()
                        .filter(|(key, _)| !without.contains(key))
                        .collect();
                }
                Ok((model, sent))
            }
            Target::Unavailable(reason) => Err(PredictError::Config(format!(
                "model {id:?} is not available: {reason}"
            ))),
        }
    }
}

impl LanguageModel for Router {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        Box::pin(async move {
            let (model, sent) = self.resolve(options)?;
            model.complete(messages, &sent).await
        })
    }

    fn identity(&self) -> String {
        "router".to_owned()
    }

    fn identity_for(&self, options: &CallOptions) -> String {
        match self.resolve(options) {
            Ok((model, sent)) => model.identity_for(&sent),
            // The call will fail before anything is cached.
            Err(_) => self.identity(),
        }
    }
}

impl std::fmt::Debug for Router {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let describe = |target: &Target| match target {
            Target::Model { model, .. } => model.identity(),
            Target::Unavailable(reason) => format!("unavailable: {reason}"),
        };
        f.debug_struct("Router")
            .field(
                "routes",
                &self
                    .routes
                    .iter()
                    .map(|(prefix, target)| (prefix, describe(target)))
                    .collect::<Vec<_>>(),
            )
            .field("fallback", &self.fallback.as_ref().map(describe))
            .finish()
    }
}
