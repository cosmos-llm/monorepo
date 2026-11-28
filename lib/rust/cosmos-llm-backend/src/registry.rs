//! The set of known backends, keyed by id.

use serde_json::Value;

use crate::spec::{BackendSet, BackendSpec, BACKEND_SET_V};

/// Why a spec was not added.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum RegistryError {
    /// Another spec already has this id. Use [`Registry::replace`] to
    /// override it on purpose.
    #[error("duplicate backend id {0:?}")]
    Duplicate(String),
    /// [`BackendSpec::validate`] failed.
    #[error("backend {id:?} is invalid: {}", errors.join("; "))]
    Invalid {
        /// The spec's id.
        id: String,
        /// What is wrong with it.
        errors: Vec<String>,
    },
    /// The file is not a backend set.
    #[error("not a backend set: {0}")]
    Malformed(String),
    /// The file's envelope version is newer than this crate reads.
    #[error("backend set version {0} is not supported (this crate reads {BACKEND_SET_V})")]
    Version(u32),
}

/// What loading a file did.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
#[non_exhaustive]
pub struct LoadReport {
    /// Ids that were added.
    pub loaded: Vec<String>,
    /// Entries that were skipped, with the reason: an unknown stream format
    /// from a newer file, a duplicate id, a failed validation. One bad entry
    /// never stops the rest from loading.
    pub skipped: Vec<String>,
}

/// Backend specs by id, in insertion order.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::Registry;
///
/// let reg = Registry::builtin();
/// assert_eq!(reg.ids(), ["claude", "codex", "codex-app-server", "pi", "opencode", "gemini"]);
/// assert!(reg.get("codex").is_some());
/// ```
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Registry {
    specs: Vec<BackendSpec>,
}

impl Registry {
    /// The source of the built-in specs.
    pub const BUILTIN_JSON: &'static str = include_str!("../data/backends.json");

    /// An empty registry.
    pub fn new() -> Self {
        Self::default()
    }

    /// The built-in specs: Claude Code, Codex (`exec` and `app-server`), pi,
    /// OpenCode and Gemini CLI.
    ///
    /// # Panics
    ///
    /// Never in a released build: the file is checked by this crate's tests.
    pub fn builtin() -> Self {
        let set: BackendSet =
            serde_json::from_str(Self::BUILTIN_JSON).expect("built-in backends parse");
        let mut reg = Self::new();
        for spec in set.backends {
            reg.insert(spec).expect("built-in backends are valid");
        }
        reg
    }

    /// Adds a spec.
    ///
    /// # Errors
    ///
    /// [`RegistryError::Duplicate`] when the id is taken, and
    /// [`RegistryError::Invalid`] when the spec does not validate.
    pub fn insert(&mut self, spec: BackendSpec) -> Result<(), RegistryError> {
        if self.get(&spec.id).is_some() {
            return Err(RegistryError::Duplicate(spec.id));
        }
        check(&spec)?;
        self.specs.push(spec);
        Ok(())
    }

    /// Adds a spec, replacing any with the same id in place. Returns the old
    /// one.
    ///
    /// # Errors
    ///
    /// [`RegistryError::Invalid`] when the spec does not validate.
    pub fn replace(&mut self, spec: BackendSpec) -> Result<Option<BackendSpec>, RegistryError> {
        check(&spec)?;
        match self.specs.iter_mut().find(|s| s.id == spec.id) {
            Some(slot) => Ok(Some(std::mem::replace(slot, spec))),
            None => {
                self.specs.push(spec);
                Ok(None)
            }
        }
    }

    /// The spec with this id.
    pub fn get(&self, id: &str) -> Option<&BackendSpec> {
        self.specs.iter().find(|s| s.id == id)
    }

    /// Every spec, in order.
    pub fn specs(&self) -> &[BackendSpec] {
        &self.specs
    }

    /// Every id, in order.
    pub fn ids(&self) -> Vec<&str> {
        self.specs.iter().map(|s| s.id.as_str()).collect()
    }

    /// Adds the specs of a [`BackendSet`] given as JSON. Entries that fail
    /// to parse, validate or insert are skipped and reported.
    ///
    /// # Errors
    ///
    /// When the text is not a backend set at all, or its version is newer
    /// than [`BACKEND_SET_V`].
    pub fn load_json(&mut self, src: &str) -> Result<LoadReport, RegistryError> {
        let v: Value =
            serde_json::from_str(src).map_err(|e| RegistryError::Malformed(e.to_string()))?;
        self.load_value(v)
    }

    /// Like [`load_json`](Self::load_json), for a `.trongo` source.
    ///
    /// # Errors
    ///
    /// As for [`load_json`](Self::load_json), plus evaluation errors.
    #[cfg(feature = "trongo")]
    pub fn load_trongo(&mut self, src: &str) -> Result<LoadReport, RegistryError> {
        let v: Value = crate::trongo::from_trongo(src).map_err(RegistryError::Malformed)?;
        self.load_value(v)
    }

    /// Adds the specs of a backend set already parsed into a value.
    ///
    /// # Errors
    ///
    /// As for [`load_json`](Self::load_json).
    pub fn load_value(&mut self, v: Value) -> Result<LoadReport, RegistryError> {
        let version = v
            .get("v")
            .and_then(Value::as_u64)
            .ok_or_else(|| RegistryError::Malformed("missing `v`".into()))?;
        if version > u64::from(BACKEND_SET_V) {
            return Err(RegistryError::Version(
                u32::try_from(version).unwrap_or(u32::MAX),
            ));
        }
        let entries = v
            .get("backends")
            .and_then(Value::as_array)
            .ok_or_else(|| RegistryError::Malformed("missing `backends` array".into()))?;
        let mut report = LoadReport::default();
        for (i, entry) in entries.iter().enumerate() {
            let label = entry
                .get("id")
                .and_then(Value::as_str)
                .map_or_else(|| format!("backends[{i}]"), |id| format!("{id:?}"));
            match serde_json::from_value::<BackendSpec>(entry.clone()) {
                Ok(spec) => {
                    let id = spec.id.clone();
                    match self.insert(spec) {
                        Ok(()) => report.loaded.push(id),
                        Err(e) => report.skipped.push(format!("{label}: {e}")),
                    }
                }
                Err(e) => report.skipped.push(format!("{label}: {e}")),
            }
        }
        Ok(report)
    }
}

fn check(spec: &BackendSpec) -> Result<(), RegistryError> {
    spec.validate().map_err(|errors| RegistryError::Invalid {
        id: spec.id.clone(),
        errors,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn spec(id: &str) -> Value {
        json!({
            "id": id,
            "bins": [id],
            "args": [{"args": ["{prompt}"]}],
            "prompt_delivery": {"methods": ["arg"]},
            "stream_format": "plain"
        })
    }

    #[test]
    fn builtin_specs_validate() {
        let reg = Registry::builtin();
        for s in reg.specs() {
            assert_eq!(s.validate(), Ok(()), "{}", s.id);
        }
    }

    #[test]
    fn duplicate_ids_are_refused() {
        let mut reg = Registry::new();
        let s: BackendSpec = serde_json::from_value(spec("a")).unwrap();
        reg.insert(s.clone()).unwrap();
        assert_eq!(
            reg.insert(s.clone()),
            Err(RegistryError::Duplicate("a".into()))
        );
        assert!(reg.replace(s).unwrap().is_some());
        assert_eq!(reg.ids(), ["a"]);
    }

    #[test]
    fn a_bad_entry_does_not_stop_the_rest() {
        let mut reg = Registry::builtin();
        let mut future = spec("future");
        future["stream_format"] = json!("some_format_from_2030");
        let src = json!({"v": 1, "backends": [spec("mine"), future, spec("claude")]});
        let report = reg.load_json(&src.to_string()).unwrap();
        assert_eq!(report.loaded, ["mine"]);
        assert_eq!(report.skipped.len(), 2);
        assert!(report.skipped[0].starts_with("\"future\""));
        assert!(report.skipped[1].contains("duplicate"));
    }

    #[test]
    fn newer_envelopes_are_refused() {
        let err = Registry::new()
            .load_json(r#"{"v": 99, "backends": []}"#)
            .unwrap_err();
        assert_eq!(err, RegistryError::Version(99));
    }

    #[test]
    fn invalid_specs_are_refused() {
        let mut bad = spec("bad");
        bad["args"] = json!([{"args": ["{nope}"]}]);
        let s: BackendSpec = serde_json::from_value(bad).unwrap();
        let err = Registry::new().insert(s).unwrap_err();
        assert!(
            err.to_string().contains("unknown placeholder {nope}"),
            "{err}"
        );
    }
}
