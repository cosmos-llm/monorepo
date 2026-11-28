//! Tool arguments from a JSON Schema, without a model.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// The `limit` used when a limit-like field has no hint and no default.
pub const DEFAULT_LIMIT: u64 = 10;

/// What the caller knows that a schema may ask for.
///
/// ```
/// use cosmos_llm_memory::connector::ArgHints;
///
/// let hints = ArgHints::new().query("payments").limit(5).value("team_id", "T42");
/// assert_eq!(hints.queries, ["payments"]);
/// ```
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ArgHints {
    /// Search terms for query-like fields (`query`, `q`, `search`, ...).
    /// A tool with such a field is called once per query, up to the
    /// per-tool budget; the first is used for a single call.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub queries: Vec<String>,
    /// For limit-like fields (`limit`, `max_results`, `page_size`, ...).
    /// [`DEFAULT_LIMIT`] when unset.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u64>,
    /// For start-date fields (`since`, `after`, `start_date`, ...), as the
    /// tool expects it, usually an ISO 8601 date.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub since: Option<String>,
    /// For end-date fields (`until`, `before`, `end_date`, ...).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<String>,
    /// Values by exact field name, such as a workspace id. They win over
    /// every guess.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub values: BTreeMap<String, Value>,
}

impl ArgHints {
    /// No hints.
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds a query.
    #[must_use]
    pub fn query(mut self, q: impl Into<String>) -> Self {
        self.queries.push(q.into());
        self
    }

    /// Sets the limit.
    #[must_use]
    pub fn limit(mut self, n: u64) -> Self {
        self.limit = Some(n);
        self
    }

    /// Sets the start date.
    #[must_use]
    pub fn since(mut self, date: impl Into<String>) -> Self {
        self.since = Some(date.into());
        self
    }

    /// Sets the end date.
    #[must_use]
    pub fn until(mut self, date: impl Into<String>) -> Self {
        self.until = Some(date.into());
        self
    }

    /// Sets the value of a field by name.
    #[must_use]
    pub fn value(mut self, field: impl Into<String>, value: impl Into<Value>) -> Self {
        self.values.insert(field.into(), value.into());
        self
    }

    /// These hints with only `query` as the query.
    pub(crate) fn with_only_query(&self, query: Option<&str>) -> Self {
        Self {
            queries: query.map(|q| vec![q.to_owned()]).unwrap_or_default(),
            ..self.clone()
        }
    }
}

/// What [`ToolArgSynth::from_schema`] came up with.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Synthesized {
    /// Arguments to call the tool with.
    Args {
        /// The arguments object.
        args: Map<String, Value>,
        /// Whether a query-like field was filled, so other queries could
        /// be tried.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        uses_query: bool,
    },
    /// The tool cannot be called without guessing.
    Skip {
        /// The required field that could not be filled, as a dotted path.
        field: String,
        /// Why.
        reason: String,
    },
}

/// What kind of value a field name asks for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FieldRole {
    Query,
    Limit,
    Since,
    Until,
    IdLike,
    Other,
}

/// The role a field's name and format suggest.
pub(crate) fn role(name: &str, schema: &Value) -> FieldRole {
    let n = name.to_ascii_lowercase().replace('-', "_");
    let format = schema.get("format").and_then(Value::as_str).unwrap_or("");
    const QUERY: [&str; 9] = [
        "query",
        "q",
        "search",
        "search_query",
        "keyword",
        "keywords",
        "term",
        "terms",
        "text",
    ];
    const LIMIT: [&str; 10] = [
        "limit",
        "max_results",
        "maxresults",
        "page_size",
        "pagesize",
        "per_page",
        "count",
        "top_k",
        "n",
        "max",
    ];
    const SINCE: [&str; 8] = [
        "since",
        "after",
        "start",
        "start_date",
        "startdate",
        "from",
        "from_date",
        "oldest",
    ];
    const UNTIL: [&str; 8] = [
        "until", "before", "end", "end_date", "enddate", "to", "to_date", "latest",
    ];
    if QUERY.contains(&n.as_str()) {
        FieldRole::Query
    } else if LIMIT.contains(&n.as_str()) {
        FieldRole::Limit
    } else if SINCE.contains(&n.as_str()) {
        FieldRole::Since
    } else if UNTIL.contains(&n.as_str()) {
        FieldRole::Until
    } else if id_like(name) || matches!(format, "uuid" | "uri" | "url") {
        FieldRole::IdLike
    } else {
        FieldRole::Other
    }
}

/// `id`, `uuid`, `*_id`, `*Id`, `*_ids`, `key`, `path`, `url`, `uri`,
/// `slug`, `handle`: fields naming one specific thing, which cannot be
/// guessed.
pub(crate) fn id_like(name: &str) -> bool {
    let n = name.to_ascii_lowercase();
    matches!(
        n.as_str(),
        "id" | "ids" | "uuid" | "key" | "path" | "url" | "uri" | "slug" | "handle"
    ) || n.ends_with("_id")
        || n.ends_with("_ids")
        || n.ends_with("-id")
        || n.ends_with("_key")
        || n.ends_with("_url")
        || n.ends_with("_path")
        || (name.ends_with("Id") || name.ends_with("Ids") || name.ends_with("ID"))
}

/// The required fields of an object schema.
pub(crate) fn required(schema: &Value) -> Vec<String> {
    schema
        .get("required")
        .and_then(Value::as_array)
        .map(|r| {
            r.iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default()
}

fn type_of(schema: &Value) -> &str {
    match schema.get("type") {
        Some(Value::String(t)) => t,
        // `["string", "null"]`: the first non-null type.
        Some(Value::Array(ts)) => ts
            .iter()
            .filter_map(Value::as_str)
            .find(|t| *t != "null")
            .unwrap_or(""),
        _ if schema.get("properties").is_some() => "object",
        _ => "",
    }
}

/// Synthesizes tool arguments from a JSON Schema. A pure function.
pub struct ToolArgSynth;

impl ToolArgSynth {
    /// Arguments for a tool whose input schema is `schema`, or a skip.
    ///
    /// Each required field is filled, in this order, from: a hint value by
    /// name; the schema's `default` or `const`; its first `enum` value; a
    /// query, limit or date hint when the name says it is one (a limit
    /// falls back to [`DEFAULT_LIMIT`], clamped to the schema's bounds); a
    /// boolean `false`; or, for a nested object, its own required fields.
    /// Anything else, and any id-like field (`id`, `*_id`, `uuid`, `url`,
    /// `path`, ...) without a hint, is a [`Synthesized::Skip`].
    ///
    /// Optional fields are left out, except query, limit and date fields
    /// when there is a hint for them (a limit always), and fields with a
    /// hint value.
    ///
    /// ```
    /// use cosmos_llm_memory::connector::{ArgHints, Synthesized, ToolArgSynth};
    /// use serde_json::json;
    ///
    /// let search = json!({"type": "object",
    ///     "properties": {"query": {"type": "string"}, "limit": {"type": "integer", "maximum": 5}},
    ///     "required": ["query"]});
    /// let Synthesized::Args { args, .. } = ToolArgSynth::from_schema(&search, &ArgHints::new().query("ledger")) else { panic!() };
    /// assert_eq!(args, *json!({"query": "ledger", "limit": 5}).as_object().unwrap());
    ///
    /// let get = json!({"type": "object", "properties": {"issue_id": {"type": "string"}}, "required": ["issue_id"]});
    /// assert!(matches!(ToolArgSynth::from_schema(&get, &ArgHints::new()), Synthesized::Skip { .. }));
    /// ```
    pub fn from_schema(schema: &Value, hints: &ArgHints) -> Synthesized {
        let mut uses_query = false;
        match object(schema, hints, "", &mut uses_query) {
            Ok(args) => Synthesized::Args { args, uses_query },
            Err((field, reason)) => Synthesized::Skip { field, reason },
        }
    }
}

type Missing = (String, String);

fn object(
    schema: &Value,
    hints: &ArgHints,
    prefix: &str,
    uses_query: &mut bool,
) -> Result<Map<String, Value>, Missing> {
    let mut args = Map::new();
    let empty = Map::new();
    let props = schema
        .get("properties")
        .and_then(Value::as_object)
        .unwrap_or(&empty);
    let required = required(schema);
    for name in &required {
        let path = format!("{prefix}{name}");
        let field = props.get(name).unwrap_or(&Value::Null);
        // A required field always fills or fails.
        if let Some(value) = fill(name, field, hints, true, &path, uses_query)? {
            args.insert(name.clone(), value);
        }
    }
    for (name, field) in props {
        if required.contains(name) {
            continue;
        }
        let path = format!("{prefix}{name}");
        if let Ok(Some(v)) = fill(name, field, hints, false, &path, uses_query) {
            args.insert(name.clone(), v);
        }
    }
    Ok(args)
}

/// A value for one field, `None` to leave an optional field out.
fn fill(
    name: &str,
    field: &Value,
    hints: &ArgHints,
    required: bool,
    path: &str,
    uses_query: &mut bool,
) -> Result<Option<Value>, Missing> {
    let missing = |reason: &str| Err((path.to_owned(), reason.to_owned()));
    if let Some(v) = hints.values.get(name) {
        return Ok(Some(v.clone()));
    }
    let ty = type_of(field);
    match role(name, field) {
        FieldRole::Query if matches!(ty, "string" | "") => {
            return match hints.queries.first() {
                Some(q) => {
                    *uses_query = true;
                    Ok(Some(Value::String(q.clone())))
                }
                None if required => missing("a required query and no query hint"),
                None => Ok(None),
            };
        }
        FieldRole::Limit if matches!(ty, "integer" | "number" | "") => {
            return Ok(Some(Value::from(clamp(
                hints.limit.unwrap_or(DEFAULT_LIMIT),
                field,
            ))));
        }
        FieldRole::Since | FieldRole::Until if matches!(ty, "string" | "") => {
            let hint = if role(name, field) == FieldRole::Since {
                &hints.since
            } else {
                &hints.until
            };
            return match hint {
                Some(d) => Ok(Some(Value::String(d.clone()))),
                None if required => missing("a required date and no date hint"),
                None => Ok(None),
            };
        }
        _ => {}
    }
    if !required {
        return Ok(None);
    }
    if let Some(v) = field.get("default").or_else(|| field.get("const")) {
        return Ok(Some(v.clone()));
    }
    if let Some(first) = field
        .get("enum")
        .and_then(Value::as_array)
        .and_then(|e| e.first())
    {
        return Ok(Some(first.clone()));
    }
    if role(name, field) == FieldRole::IdLike {
        return missing("an id-like field with no hint");
    }
    match ty {
        "boolean" => Ok(Some(Value::Bool(false))),
        "object" => {
            object(field, hints, &format!("{path}."), uses_query).map(|m| Some(Value::Object(m)))
        }
        _ => missing("a required field that cannot be guessed"),
    }
}

fn clamp(n: u64, field: &Value) -> u64 {
    let lo = field.get("minimum").and_then(Value::as_u64).unwrap_or(1);
    let hi = field
        .get("maximum")
        .and_then(Value::as_u64)
        .unwrap_or(u64::MAX);
    n.clamp(lo.min(hi), hi)
}
