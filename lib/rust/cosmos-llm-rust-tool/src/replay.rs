//! Replayable tool calls: stored read-only calls that refresh their data
//! without the model (-1136).
//!
//! A report the agent built once from tool results can be brought up to date
//! later by running the same calls again, with no model in the loop and no
//! further LLM cost. A [`ReplayableCall`] is the data that takes: the tool,
//! its arguments, the effect it had when recorded, and an [`OutputMapping`]
//! that picks and reshapes the parts of the result the report uses.
//!
//! Only read-only calls are replayed. [`ReplayableCall::record`] refuses a
//! call whose effect was not [`ToolEffect::ReadOnly`], and
//! [`refresh`] checks again against the tool as registered now, since a
//! tool can change between recording and replay. A billable tool is refused
//! too unless [`ReplayOptions::allow_billable`] is set: replay exists to
//! avoid cost. Read-only is the whole requirement; [`ToolSpec::idempotent`]
//! is not, because a refresh is meant to see new data.
//!
//! [`Transform`]s are a small fixed set of plain functions over JSON, so a
//! stored call is inert data with no code in it.
//!
//! # Examples
//!
//! ```
//! use cosmos_llm_tool::replay::{DataPath, OutputMapping, ReplayableCall, Transform};
//! use cosmos_llm_tool::{ToolDefinition, ToolEffect};
//! use serde_json::json;
//!
//! let call = ReplayableCall::new("c1", "stars", json!({"repo": "a/b"}), ToolEffect::ReadOnly)
//!     .with_mapping(
//!         OutputMapping::new()
//!             .path(DataPath::new("/n", "/stars"))
//!             .transform(Transform::Identity),
//!     );
//! let (data, _) = call.mapping.apply(&json!({"n": 5})).unwrap();
//! assert_eq!(data, json!({"stars": 5}));
//!
//! let stars = ToolDefinition::new("stars").read_only(true);
//! assert!(call.check(&stars, false).is_ok());
//! let changed = ToolDefinition::new("stars").destructive(true);
//! assert!(call.check(&changed, false).is_err(), "no longer read-only");
//! //! ```

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::definition::ToolDefinition;
#[cfg(feature = "agent")]
use crate::events::ToolOutcome;
use crate::spec::ToolEffect;
#[cfg(doc)]
use crate::spec::ToolSpec;

/// The [`ReplayableCall`] schema version.
pub const REPLAY_VERSION: u32 = 1;

/// Most rows [`Transform::CompactTable`] keeps.
pub const TABLE_MAX_ROWS: usize = 100;

/// Most columns [`Transform::CompactTable`] keeps.
pub const TABLE_MAX_COLUMNS: usize = 20;

/// Most rows [`Transform::CompactTable`] reads when collecting columns.
const TABLE_SCAN_ROWS: usize = 500;

/// One stored call.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ReplayableCall {
    /// [`REPLAY_VERSION`].
    #[serde(default = "replay_version")]
    pub v: u32,
    /// The id it is known by: the original call id, or the report's name
    /// for the source.
    pub id: String,
    /// The tool's name.
    pub tool: String,
    /// The arguments, as the tool received them.
    #[serde(default)]
    pub args: Value,
    /// The call's effect when it was recorded.
    pub effect: ToolEffect,
    /// What to keep of the result, and how to shape it.
    #[serde(default)]
    pub mapping: OutputMapping,
}

fn replay_version() -> u32 {
    REPLAY_VERSION
}

/// A recorded call and the data it produced the first time.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Recorded {
    /// The call, ready to store.
    pub call: ReplayableCall,
    /// The mapped data from the original result.
    pub data: Value,
    /// Mapping paths the original result did not have.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub missing_paths: Vec<String>,
}

impl ReplayableCall {
    /// A call with an empty mapping. Prefer [`record`](Self::record), which
    /// checks the effect; this one trusts `effect`.
    pub fn new(
        id: impl Into<String>,
        tool: impl Into<String>,
        args: Value,
        effect: ToolEffect,
    ) -> Self {
        Self {
            v: REPLAY_VERSION,
            id: id.into(),
            tool: tool.into(),
            args,
            effect,
            mapping: OutputMapping::default(),
        }
    }

    /// Sets the mapping.
    #[must_use]
    pub fn with_mapping(mut self, mapping: OutputMapping) -> Self {
        self.mapping = mapping;
        self
    }

    /// Records a call from a real result: `tool` ran with `args` and
    /// produced `outcome`.
    ///
    /// # Errors
    ///
    /// [`Refusal::NotReadOnly`] when the call's effect was not read-only,
    /// [`Refusal::FailedOutcome`] when the call failed, and
    /// [`Refusal::Mapping`] when the mapping does not fit the result.
    ///
    /// ```
    /// use cosmos_llm_tool::replay::{DataPath, OutputMapping, ReplayableCall};
    /// use cosmos_llm_tool::{ToolDefinition, ToolOutcome};
    /// use serde_json::json;
    ///
    /// let tool = ToolDefinition::new("stars").read_only(true);
    /// let outcome = ToolOutcome::text(r#"{"n": 5}"#);
    /// let mapping = OutputMapping::new().path(DataPath::new("/n", "/stars"));
    /// let recorded = ReplayableCall::record("c1", &tool, json!({}), &outcome, mapping).unwrap();
    /// assert_eq!(recorded.data, json!({"stars": 5}));
    ///
    /// let write = ToolDefinition::new("write").destructive(true);
    /// let refused = ReplayableCall::record("c2", &write, json!({}), &outcome, OutputMapping::new());
    /// assert!(refused.is_err());
    /// ```
    #[cfg(feature = "agent")]
    pub fn record(
        id: impl Into<String>,
        tool: &ToolDefinition,
        args: Value,
        outcome: &ToolOutcome,
        mapping: OutputMapping,
    ) -> Result<Recorded, Refusal> {
        let effect = tool.call_effect(&args);
        if effect != ToolEffect::ReadOnly {
            return Err(Refusal::NotReadOnly { effect });
        }
        if outcome.failed() {
            return Err(Refusal::FailedOutcome);
        }
        let call = Self::new(id, tool.name.clone(), args, effect).with_mapping(mapping);
        let raw = normalize(Value::String(outcome.as_text()));
        let (data, missing_paths) = call.mapping.apply(&raw)?;
        Ok(Recorded {
            call,
            data,
            missing_paths,
        })
    }

    /// Whether `tool`, as registered now, may replay this call.
    ///
    /// # Errors
    ///
    /// The [`Refusal`] that rules it out.
    pub fn check(&self, tool: &ToolDefinition, allow_billable: bool) -> Result<(), Refusal> {
        if self.effect != ToolEffect::ReadOnly {
            return Err(Refusal::NotReadOnly {
                effect: self.effect,
            });
        }
        let now = tool.call_effect(&self.args);
        if now != ToolEffect::ReadOnly {
            return Err(Refusal::NotReadOnly { effect: now });
        }
        if tool.billable && !allow_billable {
            return Err(Refusal::Billable);
        }
        Ok(())
    }
}

/// Why a call was not recorded or not replayed.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, thiserror::Error)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Refusal {
    /// The registry has no tool by that name.
    #[error("no tool named '{tool}' is registered")]
    UnknownTool {
        /// The name.
        tool: String,
    },
    /// The call may change something, so running it again is not a refresh.
    #[error("the call is not read-only (effect: {effect:?})")]
    NotReadOnly {
        /// Its effect.
        effect: ToolEffect,
    },
    /// Each call costs money, and replay is meant to be free.
    #[error("the tool is billable; set allow_billable to replay it")]
    Billable,
    /// The recorded call failed, so there is nothing to refresh.
    #[error("the call failed")]
    FailedOutcome,
    /// The mapping does not fit the result.
    #[error("{error}")]
    Mapping {
        /// What did not fit.
        error: MappingError,
    },
}

impl From<MappingError> for Refusal {
    fn from(error: MappingError) -> Self {
        Self::Mapping { error }
    }
}

/// Copies the value at `from` in the result to `to` in the data. Both are
/// JSON Pointers (RFC 6901); `""` is the whole value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct DataPath {
    /// Where in the result.
    pub from: String,
    /// Where in the data.
    pub to: String,
}

impl DataPath {
    /// A copy from `from` to `to`.
    pub fn new(from: impl Into<String>, to: impl Into<String>) -> Self {
        Self {
            from: from.into(),
            to: to.into(),
        }
    }
}

/// How the data is shaped after the paths are picked.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum Transform {
    /// As picked.
    #[default]
    Identity,
    /// The first array of objects (the value itself, or under `rows`,
    /// `items`, `matches`, `results` or `data`, or the first found deeper)
    /// as `{columns, rows, count, truncated}`: up to
    /// [`TABLE_MAX_COLUMNS`] columns of scalar fields and
    /// [`TABLE_MAX_ROWS`] rows. A nested value in a cell is JSON text.
    CompactTable,
    /// One headline number as `{label, value, unit?, delta?, source}`. The
    /// value is a scalar, an array's length, or the first of `value`,
    /// `count`, `total`, `score`, `amount`, searched depth first.
    MetricSummary,
}

/// What to keep of a result, and how to shape it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct OutputMapping {
    /// The copies to make. Empty keeps the whole result.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<DataPath>,
    /// The shaping applied afterwards.
    #[serde(default)]
    pub transform: Transform,
}

/// A mapping that does not fit a result.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, thiserror::Error)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum MappingError {
    /// A pointer is not of the form `""` or `/a/b`.
    #[error("'{pointer}' is not a JSON Pointer")]
    BadPointer {
        /// The pointer.
        pointer: String,
    },
    /// A `to` pointer runs through a value that is not an object.
    #[error("cannot write to '{pointer}': a parent is not an object")]
    NotAnObject {
        /// The pointer.
        pointer: String,
    },
}

impl OutputMapping {
    /// The whole result, unchanged.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds a copy.
    #[must_use]
    pub fn path(mut self, path: DataPath) -> Self {
        self.paths.push(path);
        self
    }

    /// Sets the transform.
    #[must_use]
    pub fn transform(mut self, transform: Transform) -> Self {
        self.transform = transform;
        self
    }

    /// Maps `raw`, returning the data and the `from` paths `raw` lacked.
    ///
    /// # Errors
    ///
    /// When a pointer is malformed or a `to` cannot be written.
    ///
    /// ```
    /// use cosmos_llm_tool::replay::{DataPath, OutputMapping, Transform};
    /// use serde_json::json;
    ///
    /// let m = OutputMapping::new()
    ///     .path(DataPath::new("/repo/stars", "/value"))
    ///     .path(DataPath::new("/missing", "/x"))
    ///     .transform(Transform::MetricSummary);
    /// let (data, missing) = m.apply(&json!({"repo": {"stars": 42}})).unwrap();
    /// assert_eq!(data["value"], 42);
    /// assert_eq!(missing, ["/missing"]);
    /// ```
    pub fn apply(&self, raw: &Value) -> Result<(Value, Vec<String>), MappingError> {
        let mut missing = Vec::new();
        let picked = if self.paths.is_empty() {
            raw.clone()
        } else {
            let mut out = Value::Object(Map::new());
            for p in &self.paths {
                check_pointer(&p.from)?;
                check_pointer(&p.to)?;
                match raw.pointer(&p.from) {
                    Some(v) => write_pointer(&mut out, &p.to, v.clone())?,
                    None => missing.push(p.from.clone()),
                }
            }
            out
        };
        let data = match self.transform {
            Transform::Identity => picked,
            Transform::CompactTable => compact_table(&picked),
            Transform::MetricSummary => metric_summary(&picked),
        };
        Ok((data, missing))
    }
}

fn check_pointer(p: &str) -> Result<(), MappingError> {
    if p.is_empty() || p.starts_with('/') {
        Ok(())
    } else {
        Err(MappingError::BadPointer {
            pointer: p.to_owned(),
        })
    }
}

fn unescape(token: &str) -> String {
    token.replace("~1", "/").replace("~0", "~")
}

fn write_pointer(root: &mut Value, pointer: &str, value: Value) -> Result<(), MappingError> {
    if pointer.is_empty() {
        *root = value;
        return Ok(());
    }
    let tokens: Vec<String> = pointer[1..].split('/').map(unescape).collect();
    let mut at = root;
    for (i, t) in tokens.iter().enumerate() {
        let Value::Object(map) = at else {
            return Err(MappingError::NotAnObject {
                pointer: pointer.to_owned(),
            });
        };
        if i + 1 == tokens.len() {
            map.insert(t.clone(), value);
            return Ok(());
        }
        at = map
            .entry(t.clone())
            .or_insert_with(|| Value::Object(Map::new()));
    }
    Ok(())
}

/// A tool result as JSON: a string that holds JSON is parsed, anything else
/// is kept. The loop shows the model a string as-is and other values as
/// JSON text, so a recorded outcome and a fresh run agree.
#[cfg_attr(not(any(feature = "async", feature = "agent")), allow(dead_code))]
fn normalize(v: Value) -> Value {
    match v {
        Value::String(s) => serde_json::from_str(&s).unwrap_or(Value::String(s)),
        other => other,
    }
}

fn is_scalar(v: &Value) -> bool {
    !matches!(v, Value::Array(_) | Value::Object(_))
}

fn object_rows(items: &[Value]) -> Vec<&Map<String, Value>> {
    items
        .iter()
        .filter_map(Value::as_object)
        .take(TABLE_SCAN_ROWS)
        .collect()
}

fn first_object_array(v: &Value) -> Option<Vec<&Map<String, Value>>> {
    match v {
        Value::Array(items) => Some(object_rows(items)),
        Value::Object(map) => {
            for key in ["rows", "items", "matches", "results", "data"] {
                if let Some(Value::Array(items)) = map.get(key) {
                    return Some(object_rows(items));
                }
            }
            map.values().find_map(first_object_array)
        }
        _ => None,
    }
}

fn humanize(key: &str) -> String {
    let mut out = String::new();
    let mut prev_lower = false;
    for c in key.chars() {
        if c == '_' || c == '-' {
            if !out.ends_with(' ') {
                out.push(' ');
            }
            prev_lower = false;
            continue;
        }
        if c.is_ascii_uppercase() && prev_lower {
            out.push(' ');
        }
        prev_lower = c.is_ascii_lowercase() || c.is_ascii_digit();
        out.push(c);
    }
    let out = out.trim().to_owned();
    let mut chars = out.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => key.to_owned(),
    }
}

fn compact_table(v: &Value) -> Value {
    let single;
    let rows = match first_object_array(v) {
        Some(rows) => rows,
        None => match v.as_object() {
            Some(m) => {
                single = m;
                vec![single]
            }
            None => Vec::new(),
        },
    };
    let mut keys: Vec<&str> = Vec::new();
    'scan: for row in &rows {
        for (k, cell) in row.iter() {
            if keys.len() >= TABLE_MAX_COLUMNS {
                break 'scan;
            }
            if is_scalar(cell) && !keys.contains(&k.as_str()) {
                keys.push(k);
            }
        }
    }
    let kept: Vec<Value> = rows
        .iter()
        .take(TABLE_MAX_ROWS)
        .map(|row| {
            let cells: Map<String, Value> = keys
                .iter()
                .map(|k| {
                    let cell = match row.get(*k) {
                        None => Value::Null,
                        Some(c) if is_scalar(c) => c.clone(),
                        Some(c) => Value::String(c.to_string()),
                    };
                    ((*k).to_owned(), cell)
                })
                .collect();
            Value::Object(cells)
        })
        .collect();
    json!({
        "columns": keys.iter().map(|k| json!({"key": k, "label": humanize(k)})).collect::<Vec<_>>(),
        "truncated": rows.len() > kept.len(),
        "count": rows.len(),
        "rows": kept,
    })
}

fn metric_value(v: &Value) -> Option<Value> {
    match v {
        Value::Number(_) | Value::String(_) => Some(v.clone()),
        Value::Array(items) => Some(json!(items.len())),
        Value::Object(map) => {
            for key in ["value", "count", "total", "score", "amount"] {
                match map.get(key) {
                    Some(Value::Number(n)) => return Some(Value::Number(n.clone())),
                    Some(Value::String(s)) if !s.is_empty() => return Some(json!(s)),
                    _ => {}
                }
            }
            map.values().find_map(metric_value)
        }
        _ => None,
    }
}

fn label_of(map: &Map<String, Value>, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|k| match map.get(*k) {
        Some(Value::String(s)) => Some(s.clone()),
        Some(Value::Number(n)) => Some(n.to_string()),
        _ => None,
    })
}

fn metric_summary(v: &Value) -> Value {
    if let Value::Object(map) = v {
        if map.len() == 1 {
            if let Some(inner @ Value::Object(_)) = map.values().next() {
                return metric_summary(inner);
            }
        }
    }
    let empty = Map::new();
    let map = v.as_object().unwrap_or(&empty);
    let mut out = Map::new();
    out.insert(
        "label".into(),
        json!(label_of(map, &["label", "name", "title"]).unwrap_or_else(|| "Metric".into())),
    );
    out.insert(
        "value".into(),
        metric_value(v).unwrap_or_else(|| Value::String(String::new())),
    );
    if let Some(unit) = label_of(map, &["unit"]) {
        out.insert("unit".into(), json!(unit));
    }
    if let Some(delta) = label_of(map, &["delta"]) {
        out.insert("delta".into(), json!(delta));
    }
    out.insert("source".into(), v.clone());
    Value::Object(out)
}

#[cfg(feature = "async")]
pub use refresh_impl::{refresh, ReplayOptions, ReplayResult, ReplayStatus, TimeoutKind};

#[cfg(feature = "async")]
mod refresh_impl {
    use std::time::Duration;

    use serde::{Deserialize, Serialize};
    use serde_json::Value;

    use super::{normalize, Refusal, ReplayableCall};
    use crate::executor::Executor;
    use crate::registry::Registry;

    /// Limits for [`refresh`].
    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    #[non_exhaustive]
    #[serde(default)]
    pub struct ReplayOptions {
        /// Longest one call may run, in milliseconds. A tool's own timeout
        /// still applies when it is shorter.
        pub per_call_ms: u64,
        /// Longest the whole refresh may run, in milliseconds.
        pub total_ms: u64,
        /// Calls run at once (0 is treated as 1).
        pub max_concurrent: usize,
        /// Replay billable tools too.
        pub allow_billable: bool,
    }

    impl Default for ReplayOptions {
        fn default() -> Self {
            Self {
                per_call_ms: 30_000,
                total_ms: 120_000,
                max_concurrent: 4,
                allow_billable: false,
            }
        }
    }

    impl ReplayOptions {
        /// The defaults: 30 s per call, 120 s in all, four at once, no
        /// billable tools.
        pub fn new() -> Self {
            Self::default()
        }

        /// Sets the per-call limit.
        #[must_use]
        pub fn per_call(mut self, limit: Duration) -> Self {
            self.per_call_ms = u64::try_from(limit.as_millis()).unwrap_or(u64::MAX);
            self
        }

        /// Sets the total limit.
        #[must_use]
        pub fn total(mut self, limit: Duration) -> Self {
            self.total_ms = u64::try_from(limit.as_millis()).unwrap_or(u64::MAX);
            self
        }

        /// Sets how many calls run at once.
        #[must_use]
        pub fn max_concurrent(mut self, n: usize) -> Self {
            self.max_concurrent = n;
            self
        }

        /// Allows billable tools.
        #[must_use]
        pub fn allow_billable(mut self, yes: bool) -> Self {
            self.allow_billable = yes;
            self
        }
    }

    /// Which limit stopped a call.
    #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
    #[non_exhaustive]
    #[serde(rename_all = "snake_case")]
    pub enum TimeoutKind {
        /// [`ReplayOptions::per_call_ms`], or the tool's own timeout.
        PerCall,
        /// [`ReplayOptions::total_ms`].
        Total,
    }

    /// What happened to one call.
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[non_exhaustive]
    #[serde(tag = "type", rename_all = "snake_case")]
    pub enum ReplayStatus {
        /// It ran and the data is fresh.
        Refreshed {
            /// The mapped data.
            data: Value,
            /// Mapping paths the new result lacked.
            #[serde(default, skip_serializing_if = "Vec::is_empty")]
            missing_paths: Vec<String>,
        },
        /// It was not run.
        Refused {
            /// Why.
            refusal: Refusal,
        },
        /// It did not finish in time.
        TimedOut {
            /// Which limit.
            limit: TimeoutKind,
            /// The limit, in milliseconds.
            after_ms: u64,
        },
        /// The tool returned an error.
        Failed {
            /// The error.
            message: String,
        },
    }

    /// The outcome of one call in a [`refresh`].
    #[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
    #[non_exhaustive]
    pub struct ReplayResult {
        /// [`ReplayableCall::id`].
        pub id: String,
        /// What happened.
        pub status: ReplayStatus,
    }

    impl ReplayResult {
        /// The fresh data, when the call refreshed.
        pub fn data(&self) -> Option<&Value> {
            match &self.status {
                ReplayStatus::Refreshed { data, .. } => Some(data),
                _ => None,
            }
        }
    }

    /// Runs each stored call again and maps its result, with no model
    /// involved. One result per call, in the same order.
    ///
    /// A call is refused, not run, when its tool is missing or is no longer
    /// read-only (or is billable without
    /// [`ReplayOptions::allow_billable`]). One call failing or timing out
    /// leaves the others to finish. Calls still running when the total limit
    /// passes are reported as [`TimeoutKind::Total`].
    ///
    /// ```
    /// use cosmos_llm_tool::replay::{refresh, ReplayOptions, ReplayableCall, ReplayStatus};
    /// use cosmos_llm_tool::{Registry, ToolDefinition, ToolEffect};
    /// use serde_json::json;
    ///
    /// # tokio_test::block_on(async {
    /// let mut reg = Registry::new();
    /// reg.register(ToolDefinition::new("stars").read_only(true).handler(|_| Ok(json!(9))));
    /// reg.register(ToolDefinition::new("post").destructive(true).handler(|_| Ok(json!("ok"))));
    ///
    /// let calls = [
    ///     ReplayableCall::new("a", "stars", json!({}), ToolEffect::ReadOnly),
    ///     ReplayableCall::new("b", "post", json!({}), ToolEffect::ReadOnly),
    /// ];
    /// let out = refresh(&calls, &reg, &ReplayOptions::new()).await;
    /// assert_eq!(out[0].data(), Some(&json!(9)));
    /// assert!(matches!(out[1].status, ReplayStatus::Refused { .. }));
    /// # })
    /// ```
    pub async fn refresh(
        calls: &[ReplayableCall],
        registry: &Registry,
        opts: &ReplayOptions,
    ) -> Vec<ReplayResult> {
        use futures_util::stream::{self, StreamExt};

        let per_call = Duration::from_millis(opts.per_call_ms);
        let deadline = tokio::time::Instant::now() + Duration::from_millis(opts.total_ms);

        stream::iter(calls)
            .map(|call| one(call, registry, per_call, deadline, opts))
            .buffered(opts.max_concurrent.max(1))
            .collect()
            .await
    }

    async fn one(
        call: &ReplayableCall,
        registry: &Registry,
        per_call: Duration,
        deadline: tokio::time::Instant,
        opts: &ReplayOptions,
    ) -> ReplayResult {
        let status = match registry.get(&call.tool) {
            None => ReplayStatus::Refused {
                refusal: Refusal::UnknownTool {
                    tool: call.tool.clone(),
                },
            },
            Some(tool) => match call.check(tool, opts.allow_billable) {
                Err(refusal) => ReplayStatus::Refused { refusal },
                Ok(()) => run(call, tool, per_call, deadline, opts).await,
            },
        };
        ReplayResult {
            id: call.id.clone(),
            status,
        }
    }

    async fn run(
        call: &ReplayableCall,
        tool: &crate::ToolDefinition,
        per_call: Duration,
        deadline: tokio::time::Instant,
        opts: &ReplayOptions,
    ) -> ReplayStatus {
        let now = tokio::time::Instant::now();
        if now >= deadline {
            return ReplayStatus::TimedOut {
                limit: TimeoutKind::Total,
                after_ms: opts.total_ms,
            };
        }
        let (limit, kind, after_ms) = if now + per_call <= deadline {
            (per_call, TimeoutKind::PerCall, opts.per_call_ms)
        } else {
            (deadline - now, TimeoutKind::Total, opts.total_ms)
        };
        let result =
            tokio::time::timeout(limit, Executor::execute_async(tool, call.args.clone())).await;
        match result {
            Err(_) => ReplayStatus::TimedOut {
                limit: kind,
                after_ms,
            },
            Ok(Err(crate::ToolError::Timeout { elapsed, .. })) => ReplayStatus::TimedOut {
                limit: TimeoutKind::PerCall,
                after_ms: u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX),
            },
            Ok(Err(e)) => ReplayStatus::Failed {
                message: e.to_string(),
            },
            Ok(Ok(value)) => match call.mapping.apply(&normalize(value)) {
                Ok((data, missing_paths)) => ReplayStatus::Refreshed {
                    data,
                    missing_paths,
                },
                Err(e) => ReplayStatus::Refused {
                    refusal: Refusal::Mapping { error: e },
                },
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compact_table_finds_rows_and_keeps_scalars() {
        let v = json!({"meta": {"page": 1}, "items": [
            {"full_name": "a/b", "stars": 3, "owner": {"login": "a"}},
            {"full_name": "c/d", "forks": 1},
        ]});
        let t = compact_table(&v);
        assert_eq!(
            t["columns"],
            json!([
                {"key": "full_name", "label": "Full name"},
                {"key": "stars", "label": "Stars"},
                {"key": "forks", "label": "Forks"},
            ])
        );
        assert_eq!(
            t["rows"][1],
            json!({"full_name": "c/d", "stars": null, "forks": 1})
        );
        assert_eq!(t["count"], 2);
        assert_eq!(t["truncated"], false);
    }

    #[test]
    fn compact_table_caps_rows() {
        let rows: Vec<Value> = (0..150).map(|i| json!({"i": i})).collect();
        let t = compact_table(&Value::Array(rows));
        assert_eq!(t["rows"].as_array().unwrap().len(), TABLE_MAX_ROWS);
        assert_eq!(t["count"], 150);
        assert_eq!(t["truncated"], true);
    }

    #[test]
    fn metric_summary_picks_the_headline() {
        let m = metric_summary(&json!({"repo": {"name": "cosmos", "count": 12, "unit": "stars"}}));
        assert_eq!(m["label"], "cosmos");
        assert_eq!(m["value"], 12);
        assert_eq!(m["unit"], "stars");
        assert_eq!(metric_summary(&json!([1, 2, 3]))["value"], 3);
        assert_eq!(metric_summary(&json!(7))["label"], "Metric");
    }

    #[test]
    fn mapping_writes_nested_targets_and_rejects_bad_pointers() {
        let m = OutputMapping::new().path(DataPath::new("/a/0", "/x/y"));
        let (data, missing) = m.apply(&json!({"a": [5]})).unwrap();
        assert_eq!(data, json!({"x": {"y": 5}}));
        assert!(missing.is_empty());
        let bad = OutputMapping::new().path(DataPath::new("a", "/x"));
        assert!(matches!(
            bad.apply(&json!({})),
            Err(MappingError::BadPointer { .. })
        ));
        let clash = OutputMapping::new()
            .path(DataPath::new("/a", "/x"))
            .path(DataPath::new("/a", "/x/y"));
        assert!(matches!(
            clash.apply(&json!({"a": 1})),
            Err(MappingError::NotAnObject { .. })
        ));
    }

    #[test]
    fn normalize_parses_json_text() {
        assert_eq!(normalize(json!("{\"a\":1}")), json!({"a": 1}));
        assert_eq!(normalize(json!("plain")), json!("plain"));
        assert_eq!(normalize(json!(3)), json!(3));
    }
}
