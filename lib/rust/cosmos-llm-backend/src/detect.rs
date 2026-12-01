//! Finding installed backends and probing what they support.
//!
//! [`Detector::detect`] probes every spec in parallel. Each probe has its own
//! timeout and each backend is isolated, so a CLI that hangs or crashes is
//! reported as unavailable while the others are still returned. Detection
//! probes the exact executable a run will spawn ([`Detected::path`]).
//!
//! Results are cached by spec, executable path, size and modification time,
//! so reinstalling a CLI invalidates its entry.

use std::collections::{BTreeMap, HashMap};
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::exec::{probe, ProbeResult};
use crate::spec::{BackendSpec, ModelListFormat, ModelOption, ModelSource, ProbeMethod};

/// The value passed to a [`ProbeMethod::RejectCheck`] probe. No option can
/// accept it, so the CLI fails before it does any work.
pub const REJECT_PROBE_VALUE: &str = "__cosmos_capability_probe__";

/// Output fragments (lower-cased) that mean the CLI does not know an option:
/// commander, yargs and clap wordings.
pub const UNKNOWN_OPTION_MARKERS: &[&str] = &[
    "unknown option",
    "unknown argument",
    "unexpected argument",
    "unrecognized option",
];

/// What detection found for one spec.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Detected {
    /// The spec's id.
    pub id: String,
    /// The executable was found and its version probe succeeded.
    pub available: bool,
    /// The executable runs will spawn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<PathBuf>,
    /// The first line the version probe printed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// Whether the CLI is logged in.
    #[serde(default)]
    pub auth: AuthStatus,
    /// Each probed capability, on or off. A probe that could not decide
    /// leaves its capability off.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub capabilities: BTreeMap<String, bool>,
    /// The models it accepts.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<ModelOption>,
    /// Where [`models`](Self::models) came from.
    #[serde(default)]
    pub models_source: ModelsSource,
    /// What went wrong or was assumed along the way.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub diagnostics: Vec<Diagnostic>,
    /// Digests of the tool policies a canary showed to hold on this
    /// executable ([`crate::verify`]). [`plan`](crate::plan) refuses any
    /// other policy.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub verified_policies: Vec<String>,
}

impl Detected {
    /// A detection result for a spec that was not probed: unavailable, with
    /// nothing known.
    pub fn unavailable(id: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            available: false,
            path: None,
            version: None,
            auth: AuthStatus::Unknown,
            capabilities: BTreeMap::new(),
            models: Vec::new(),
            models_source: ModelsSource::Static,
            diagnostics: Vec::new(),
            verified_policies: Vec::new(),
        }
    }

    /// A result for an executable at `path` that is assumed to work, with no
    /// capabilities: for callers that skip detection.
    pub fn assume(id: impl Into<String>, path: impl Into<PathBuf>) -> Self {
        Self {
            available: true,
            path: Some(path.into()),
            ..Self::unavailable(id)
        }
    }

    /// Whether the capability was detected.
    pub fn has(&self, capability: &str) -> bool {
        self.capabilities.get(capability).copied().unwrap_or(false)
    }

    /// Whether a canary passed for the policy with this
    /// [digest](crate::policy::ToolPolicy::digest).
    pub fn policy_verified(&self, digest: &str) -> bool {
        self.verified_policies.iter().any(|d| d == digest)
    }

    /// Records that a canary passed for `policy`, for callers that ran one
    /// themselves or keep results across processes.
    #[must_use]
    pub fn with_verified_policy(mut self, policy: &crate::policy::ToolPolicy) -> Self {
        let digest = policy.digest();
        if !self.policy_verified(&digest) {
            self.verified_policies.push(digest);
        }
        self
    }

    /// Sets a capability, for callers that know better than the probe.
    #[must_use]
    pub fn with_capability(mut self, capability: impl Into<String>, on: bool) -> Self {
        self.capabilities.insert(capability.into(), on);
        self
    }

    fn diag(&mut self, code: DiagnosticCode, message: impl Into<String>) {
        self.diagnostics.push(Diagnostic {
            code,
            message: message.into(),
        });
    }
}

/// Whether a backend is logged in.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum AuthStatus {
    /// The auth probe succeeded.
    Ok,
    /// The auth probe said it is not logged in.
    Missing,
    /// There is no auth probe, or it could not decide.
    #[default]
    Unknown,
}

/// Where a model list came from.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum ModelsSource {
    /// The spec's fixed list.
    #[default]
    Static,
    /// The CLI's own list.
    Live,
    /// The list command failed; this is the spec's fallback.
    Fallback,
}

/// One note from detection.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Diagnostic {
    /// What kind of note.
    pub code: DiagnosticCode,
    /// Detail for a human.
    pub message: String,
}

/// The kinds of [`Diagnostic`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum DiagnosticCode {
    /// No executable from `bins` was found.
    NotFound,
    /// A probe ran past its timeout.
    ProbeTimedOut,
    /// A probe could not start or exited non-zero.
    ProbeFailed,
    /// The auth probe said the CLI is not logged in.
    AuthMissing,
    /// The model list command failed, so the fallback list is used.
    ModelsFallback,
}

/// Settings for [`Detector`].
#[derive(Debug, Clone)]
#[non_exhaustive]
pub struct DetectOptions {
    /// Timeout for each version, auth, help and capability probe.
    pub probe_timeout: Duration,
    /// Timeout for the model-list command, which may call the network.
    pub models_timeout: Duration,
    /// Directories to search instead of `PATH`.
    pub search_path: Option<OsString>,
    /// Extra environment for probes.
    pub env: BTreeMap<String, String>,
}

impl Default for DetectOptions {
    fn default() -> Self {
        Self {
            probe_timeout: Duration::from_secs(5),
            models_timeout: Duration::from_secs(15),
            search_path: None,
            env: BTreeMap::new(),
        }
    }
}

impl DetectOptions {
    /// Sets the per-probe timeout.
    #[must_use]
    pub fn probe_timeout(mut self, t: Duration) -> Self {
        self.probe_timeout = t;
        self
    }

    /// Sets the model-list timeout.
    #[must_use]
    pub fn models_timeout(mut self, t: Duration) -> Self {
        self.models_timeout = t;
        self
    }

    /// Searches these directories instead of `PATH`.
    #[must_use]
    pub fn search_path(mut self, p: impl Into<OsString>) -> Self {
        self.search_path = Some(p.into());
        self
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct CacheKey {
    spec: String,
    path: PathBuf,
    len: u64,
    modified: Option<SystemTime>,
}

/// Probes backends, caching the results.
#[derive(Debug, Default)]
pub struct Detector {
    options: DetectOptions,
    cache: Mutex<HashMap<CacheKey, Detected>>,
    /// Canary results by executable and policy digest
    /// ([`crate::verify`]).
    checks: Mutex<HashMap<(CacheKey, String), crate::verify::PolicyCheck>>,
}

impl Detector {
    /// A detector with these options.
    pub fn new(options: DetectOptions) -> Self {
        Self {
            options,
            cache: Mutex::new(HashMap::new()),
            checks: Mutex::new(HashMap::new()),
        }
    }

    /// The options in use.
    pub fn options(&self) -> &DetectOptions {
        &self.options
    }

    /// Probes every spec in parallel and returns one result per spec, in
    /// the same order.
    pub async fn detect(&self, specs: &[BackendSpec]) -> Vec<Detected> {
        futures_util::future::join_all(specs.iter().map(|s| self.detect_one(s))).await
    }

    /// Probes one spec, or returns its cached result.
    pub async fn detect_one(&self, spec: &BackendSpec) -> Detected {
        let Some(path) = resolve(spec, self.options.search_path.as_deref()) else {
            let mut d = Detected::unavailable(&spec.id);
            d.diag(
                DiagnosticCode::NotFound,
                format!("none of {:?} found", spec.bins),
            );
            return d;
        };
        let key = cache_key(spec, &path);
        if let Some(key) = &key {
            let hit = self.cache.lock().expect("cache lock").get(key).cloned();
            if let Some(hit) = hit {
                return self.with_passed_checks(key, hit);
            }
        }
        let detected = probe_spec(spec, path, &self.options).await;
        // Only cache a definite answer: a timeout may be a slow first start.
        let timed_out = detected
            .diagnostics
            .iter()
            .any(|d| d.code == DiagnosticCode::ProbeTimedOut);
        if let (Some(key), false) = (&key, timed_out) {
            self.cache
                .lock()
                .expect("cache lock")
                .insert(key.clone(), detected.clone());
        }
        match &key {
            Some(key) => self.with_passed_checks(key, detected),
            None => detected,
        }
    }

    /// `detected` with every policy that passed its canary on this
    /// executable.
    fn with_passed_checks(&self, key: &CacheKey, mut detected: Detected) -> Detected {
        let checks = self.checks.lock().expect("checks lock");
        for ((k, digest), check) in checks.iter() {
            if k == key && check.passed() && !detected.policy_verified(digest) {
                detected.verified_policies.push(digest.clone());
            }
        }
        detected.verified_policies.sort();
        detected
    }

    pub(crate) fn cached_check(
        &self,
        key: &CacheKey,
        digest: &str,
    ) -> Option<crate::verify::PolicyCheck> {
        self.checks
            .lock()
            .expect("checks lock")
            .get(&(key.clone(), digest.to_owned()))
            .cloned()
    }

    pub(crate) fn store_check(
        &self,
        key: CacheKey,
        digest: String,
        check: crate::verify::PolicyCheck,
    ) {
        self.checks
            .lock()
            .expect("checks lock")
            .insert((key, digest), check);
    }

    /// Forgets every cached result.
    pub fn clear(&self) {
        self.cache.lock().expect("cache lock").clear();
        self.checks.lock().expect("checks lock").clear();
    }
}

pub(crate) fn cache_key(spec: &BackendSpec, path: &Path) -> Option<CacheKey> {
    let meta = std::fs::metadata(path).ok()?;
    Some(CacheKey {
        spec: serde_json::to_string(spec).ok()?,
        path: path.to_path_buf(),
        len: meta.len(),
        modified: meta.modified().ok(),
    })
}

async fn probe_spec(spec: &BackendSpec, path: PathBuf, opts: &DetectOptions) -> Detected {
    let mut env = spec.env.clone();
    env.extend(opts.env.clone());
    let mut d = Detected::unavailable(&spec.id);
    d.path = Some(path.clone());

    match probe(&path, &spec.version_args, &env, opts.probe_timeout).await {
        ProbeResult::Exited {
            code: Some(0),
            stdout,
            output,
        } => {
            let text = if stdout.trim().is_empty() {
                output
            } else {
                stdout
            };
            d.version = text
                .lines()
                .map(str::trim)
                .find(|l| !l.is_empty())
                .map(str::to_owned);
            d.available = true;
        }
        other => {
            note_failure(&mut d, "version", &other);
            return d;
        }
    }

    let auth = probe_auth(spec, &path, &env, opts);
    let help = probe_help(spec, &path, &env, opts);
    let rejects = probe_rejects(spec, &path, &env, opts);
    let models = probe_models(spec, &path, &env, opts);
    let (auth, help, rejects, models) = futures_util::join!(auth, help, rejects, models);

    let (status, notes) = auth;
    d.auth = status;
    d.diagnostics.extend(notes);
    for (cap, on, notes) in help.into_iter().chain(rejects) {
        d.capabilities.insert(cap, on);
        d.diagnostics.extend(notes);
    }
    let (list, source, notes) = models;
    d.models = list;
    d.models_source = source;
    d.diagnostics.extend(notes);
    d
}

fn note_failure(d: &mut Detected, what: &str, result: &ProbeResult) {
    match result {
        ProbeResult::TimedOut => d.diag(
            DiagnosticCode::ProbeTimedOut,
            format!("{what} probe timed out"),
        ),
        ProbeResult::SpawnFailed(e) => d.diag(
            DiagnosticCode::ProbeFailed,
            format!("{what} probe could not start: {e}"),
        ),
        ProbeResult::Exited { code, output, .. } => d.diag(
            DiagnosticCode::ProbeFailed,
            format!(
                "{what} probe exited with {}: {}",
                code.map_or_else(|| "a signal".to_owned(), |c| c.to_string()),
                first_line(output)
            ),
        ),
    }
}

fn first_line(s: &str) -> &str {
    s.lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("")
}

fn diagnostic(code: DiagnosticCode, message: String) -> Diagnostic {
    Diagnostic { code, message }
}

async fn probe_auth(
    spec: &BackendSpec,
    path: &Path,
    env: &BTreeMap<String, String>,
    opts: &DetectOptions,
) -> (AuthStatus, Vec<Diagnostic>) {
    let Some(auth) = &spec.auth_probe else {
        return (AuthStatus::Unknown, Vec::new());
    };
    let result = probe(path, &auth.args, env, opts.probe_timeout).await;
    let status = classify_auth(&result, &auth.missing_patterns);
    let mut notes = Vec::new();
    match (&result, status) {
        (ProbeResult::TimedOut, _) => notes.push(diagnostic(
            DiagnosticCode::ProbeTimedOut,
            "auth probe timed out".into(),
        )),
        (_, AuthStatus::Missing) => notes.push(diagnostic(
            DiagnosticCode::AuthMissing,
            format!("not logged in: {}", first_line(output_of(&result))),
        )),
        _ => {}
    }
    (status, notes)
}

fn output_of(r: &ProbeResult) -> &str {
    match r {
        ProbeResult::Exited { output, .. } => output,
        _ => "",
    }
}

/// Exit 0 without a "missing" pattern is logged in; a non-zero exit or a
/// pattern is not; anything else is unknown.
fn classify_auth(result: &ProbeResult, missing: &[String]) -> AuthStatus {
    match result {
        ProbeResult::Exited { code, output, .. } => {
            let lower = output.to_lowercase();
            if missing.iter().any(|p| lower.contains(&p.to_lowercase())) {
                AuthStatus::Missing
            } else if *code == Some(0) {
                AuthStatus::Ok
            } else if code.is_some() {
                AuthStatus::Missing
            } else {
                AuthStatus::Unknown
            }
        }
        _ => AuthStatus::Unknown,
    }
}

type CapResult = (String, bool, Vec<Diagnostic>);

async fn probe_help(
    spec: &BackendSpec,
    path: &Path,
    env: &BTreeMap<String, String>,
    opts: &DetectOptions,
) -> Vec<CapResult> {
    let wanted: Vec<_> = spec
        .capabilities_probe
        .iter()
        .filter(|p| p.method == ProbeMethod::Help)
        .collect();
    if wanted.is_empty() {
        return Vec::new();
    }
    let result = probe(path, &spec.help_args, env, opts.probe_timeout).await;
    // Help output is read whatever the exit code: some CLIs exit 1 after
    // printing it.
    let (text, note) = match &result {
        ProbeResult::Exited { output, .. } => (output.as_str(), None),
        ProbeResult::TimedOut => (
            "",
            Some(diagnostic(
                DiagnosticCode::ProbeTimedOut,
                "help probe timed out".into(),
            )),
        ),
        ProbeResult::SpawnFailed(e) => (
            "",
            Some(diagnostic(
                DiagnosticCode::ProbeFailed,
                format!("help probe could not start: {e}"),
            )),
        ),
    };
    let mut out: Vec<CapResult> = wanted
        .iter()
        .map(|p| (p.capability.clone(), text.contains(&p.flag), Vec::new()))
        .collect();
    if let (Some(note), Some(first)) = (note, out.first_mut()) {
        first.2.push(note);
    }
    out
}

async fn probe_rejects(
    spec: &BackendSpec,
    path: &Path,
    env: &BTreeMap<String, String>,
    opts: &DetectOptions,
) -> Vec<CapResult> {
    let checks = spec
        .capabilities_probe
        .iter()
        .filter(|p| p.method == ProbeMethod::RejectCheck)
        .map(|p| async move {
            let mut args = spec.probe_args_prefix.clone();
            args.push(p.flag.clone());
            args.push(REJECT_PROBE_VALUE.to_owned());
            let result = probe(path, &args, env, opts.probe_timeout).await;
            let mut notes = Vec::new();
            if result == ProbeResult::TimedOut {
                notes.push(diagnostic(
                    DiagnosticCode::ProbeTimedOut,
                    format!("{} probe timed out", p.flag),
                ));
            }
            (p.capability.clone(), accepts_flag(&result, &p.flag), notes)
        });
    futures_util::future::join_all(checks).await
}

/// Support needs positive evidence: the output names the flag and is not an
/// unknown-option complaint. A clean exit means the CLI ignored the probe
/// value, which proves nothing.
fn accepts_flag(result: &ProbeResult, flag: &str) -> bool {
    match result {
        ProbeResult::Exited { code, output, .. } if *code != Some(0) => {
            let lower = output.to_lowercase();
            output.contains(flag) && !UNKNOWN_OPTION_MARKERS.iter().any(|m| lower.contains(m))
        }
        _ => false,
    }
}

async fn probe_models(
    spec: &BackendSpec,
    path: &Path,
    env: &BTreeMap<String, String>,
    opts: &DetectOptions,
) -> (Vec<ModelOption>, ModelsSource, Vec<Diagnostic>) {
    match &spec.models {
        ModelSource::Static { models } => (models.clone(), ModelsSource::Static, Vec::new()),
        ModelSource::Command {
            args,
            format,
            fallback,
        } => {
            let result = probe(path, args, env, opts.models_timeout).await;
            if let ProbeResult::Exited {
                code: Some(0),
                stdout,
                ..
            } = &result
            {
                let models = parse_models(stdout, *format);
                if !models.is_empty() {
                    return (models, ModelsSource::Live, Vec::new());
                }
            }
            let why = match result {
                ProbeResult::TimedOut => "timed out".to_owned(),
                ProbeResult::SpawnFailed(e) => format!("could not start: {e}"),
                ProbeResult::Exited { code: Some(0), .. } => "printed no models".to_owned(),
                ProbeResult::Exited { code, .. } => format!("exited with {code:?}"),
            };
            (
                fallback.clone(),
                ModelsSource::Fallback,
                vec![diagnostic(
                    DiagnosticCode::ModelsFallback,
                    format!("model list {why}"),
                )],
            )
        }
    }
}

/// Reads a model list printed by a CLI.
///
/// # Examples
///
/// ```
/// use cosmos_llm_backend::detect::parse_models;
/// use cosmos_llm_backend::ModelListFormat;
///
/// let m = parse_models("anthropic/sonnet  (default)\nopenai/gpt-5\n", ModelListFormat::Lines);
/// assert_eq!(m[0].id, "anthropic/sonnet");
/// let m = parse_models(r#"{"models":[{"slug":"gpt-5","display_name":"GPT-5"}]}"#, ModelListFormat::Json);
/// assert_eq!(m[0].label.as_deref(), Some("GPT-5"));
/// ```
pub fn parse_models(text: &str, format: ModelListFormat) -> Vec<ModelOption> {
    fn push(out: &mut Vec<ModelOption>, m: ModelOption) {
        if !m.id.is_empty() && !out.iter().any(|o| o.id == m.id) {
            out.push(m);
        }
    }
    let mut out: Vec<ModelOption> = Vec::new();
    match format {
        ModelListFormat::Lines => {
            for line in text.lines() {
                if let Some(id) = line.split_whitespace().next() {
                    push(&mut out, ModelOption::new(id));
                }
            }
        }
        ModelListFormat::Json => {
            let Ok(v) = serde_json::from_str::<Value>(text) else {
                return out;
            };
            let list = v
                .as_array()
                .or_else(|| v.get("models").and_then(Value::as_array));
            for item in list.into_iter().flatten() {
                if let Some(id) = item.as_str() {
                    push(&mut out, ModelOption::new(id));
                    continue;
                }
                if item.get("visibility").and_then(Value::as_str) == Some("hidden") {
                    continue;
                }
                let id = ["slug", "id"]
                    .iter()
                    .find_map(|k| item.get(*k).and_then(Value::as_str));
                let Some(id) = id else { continue };
                let label = ["display_name", "name"]
                    .iter()
                    .find_map(|k| item.get(*k).and_then(Value::as_str))
                    .filter(|l| *l != id)
                    .map(str::to_owned);
                push(
                    &mut out,
                    ModelOption {
                        id: id.to_owned(),
                        label,
                    },
                );
            }
        }
    }
    out
}

/// Finds the first of a spec's `bins` that exists, searching `search_path`
/// (or `PATH`).
pub fn resolve(spec: &BackendSpec, search_path: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    let path_var = match search_path {
        Some(p) => Some(p.to_owned()),
        None => std::env::var_os("PATH"),
    };
    spec.bins
        .iter()
        .filter(|b| !b.trim().is_empty())
        .find_map(|bin| resolve_bin(bin, path_var.as_deref()))
}

fn resolve_bin(bin: &str, path_var: Option<&std::ffi::OsStr>) -> Option<PathBuf> {
    let candidate = Path::new(bin);
    if candidate.components().count() > 1 || candidate.is_absolute() {
        return is_executable(candidate).then(|| candidate.to_path_buf());
    }
    let dirs = std::env::split_paths(path_var?).collect::<Vec<_>>();
    for dir in dirs {
        for name in executable_names(bin) {
            let full = dir.join(&name);
            if is_executable(&full) {
                return Some(full);
            }
        }
    }
    None
}

#[cfg(windows)]
fn executable_names(bin: &str) -> Vec<String> {
    let exts = std::env::var("PATHEXT").unwrap_or_else(|_| ".EXE;.CMD;.BAT;.COM".into());
    let mut names = vec![bin.to_owned()];
    names.extend(
        exts.split(';')
            .filter(|e| !e.is_empty())
            .map(|e| format!("{bin}{}", e.to_lowercase())),
    );
    names
}

#[cfg(not(windows))]
fn executable_names(bin: &str) -> Vec<String> {
    vec![bin.to_owned()]
}

#[cfg(unix)]
fn is_executable(p: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(p).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(p: &Path) -> bool {
    p.is_file()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn exited(code: i32, output: &str) -> ProbeResult {
        ProbeResult::Exited {
            code: Some(code),
            output: output.into(),
            stdout: String::new(),
        }
    }

    #[test]
    fn reject_check_needs_the_flag_named_without_an_unknown_option() {
        let flag = "--thinking-display";
        let known = exited(
            1,
            "error: option '--thinking-display <mode>' argument '__cosmos_capability_probe__' is invalid",
        );
        assert!(accepts_flag(&known, flag));
        assert!(!accepts_flag(
            &exited(1, "error: unknown option '--thinking-display'"),
            flag
        ));
        assert!(!accepts_flag(
            &exited(2, "error: unexpected argument '--thinking-display' found"),
            flag
        ));
        assert!(!accepts_flag(&exited(0, "--thinking-display"), flag));
        assert!(!accepts_flag(&exited(1, "something else broke"), flag));
        assert!(!accepts_flag(&ProbeResult::TimedOut, flag));
    }

    #[test]
    fn auth_classification() {
        let missing = vec!["not logged in".to_owned()];
        assert_eq!(classify_auth(&exited(0, "ok"), &missing), AuthStatus::Ok);
        assert_eq!(
            classify_auth(&exited(0, "Not logged in"), &missing),
            AuthStatus::Missing
        );
        assert_eq!(classify_auth(&exited(1, ""), &missing), AuthStatus::Missing);
        assert_eq!(
            classify_auth(&ProbeResult::TimedOut, &missing),
            AuthStatus::Unknown
        );
    }

    #[test]
    fn json_models_skip_hidden_and_duplicates() {
        let m = parse_models(
            r#"[{"slug":"a"},{"id":"a"},{"slug":"h","visibility":"hidden"},"b"]"#,
            ModelListFormat::Json,
        );
        let ids: Vec<_> = m.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids, ["a", "b"]);
        assert!(parse_models("not json", ModelListFormat::Json).is_empty());
    }
}
