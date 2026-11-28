//! Ranking, planning and running reads against connectors.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, OnceLock};

use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use super::synth::{id_like, required, ArgHints, Synthesized, ToolArgSynth};

/// The report format version.
pub const EXPLORE_REPORT_V: u32 = 1;

/// The score taken off a tool for each required id-like field without a
/// hint: such a tool reads one specific thing, and the id would have to be
/// guessed.
pub const ID_PENALTY: i64 = 25;

/// Words that suggest a tool gives an overview, used when the caller sets
/// no keywords.
pub const DEFAULT_KEYWORDS: [&str; 9] = [
    "list", "search", "recent", "find", "query", "summary", "overview", "profile", "me",
];

/// A boxed future, as [`Connector`] returns.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// A tool on a connector, as data.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ConnectorTool {
    /// The connector (MCP server) it belongs to.
    pub server: String,
    /// Its name.
    pub name: String,
    /// What it does.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub description: String,
    /// Its arguments, as a JSON Schema.
    #[serde(default = "empty_schema")]
    pub input_schema: Value,
    /// MCP's `readOnlyHint`, when the server gave one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_only: Option<bool>,
}

fn empty_schema() -> Value {
    json!({"type": "object"})
}

impl ConnectorTool {
    /// A tool with no arguments and no read-only hint.
    pub fn new(server: impl Into<String>, name: impl Into<String>) -> Self {
        Self {
            server: server.into(),
            name: name.into(),
            description: String::new(),
            input_schema: empty_schema(),
            read_only: None,
        }
    }

    /// Sets the description.
    #[must_use]
    pub fn describe(mut self, description: impl Into<String>) -> Self {
        self.description = description.into();
        self
    }

    /// Sets the input schema.
    #[must_use]
    pub fn schema(mut self, schema: Value) -> Self {
        self.input_schema = schema;
        self
    }

    /// Sets the read-only hint.
    #[must_use]
    pub fn read_only(mut self, read_only: bool) -> Self {
        self.read_only = Some(read_only);
        self
    }

    /// One entry of an MCP `tools/list` result (`name`, `description`,
    /// `inputSchema`, `annotations.readOnlyHint`), or `None` without a name.
    ///
    /// ```
    /// use cosmos_llm_memory::connector::ConnectorTool;
    /// use serde_json::json;
    ///
    /// let t = ConnectorTool::from_mcp("linear", &json!({
    ///     "name": "list_issues", "inputSchema": {"type": "object"},
    ///     "annotations": {"readOnlyHint": true}})).unwrap();
    /// assert_eq!(t.read_only, Some(true));
    /// ```
    pub fn from_mcp(server: &str, tool: &Value) -> Option<Self> {
        let name = tool.get("name")?.as_str().filter(|n| !n.is_empty())?;
        Some(Self {
            server: server.to_owned(),
            name: name.to_owned(),
            description: tool
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned(),
            input_schema: tool
                .get("inputSchema")
                .filter(|s| s.is_object())
                .cloned()
                .unwrap_or_else(empty_schema),
            read_only: tool
                .pointer("/annotations/readOnlyHint")
                .and_then(Value::as_bool),
        })
    }

    /// Every tool in an MCP `tools/list` result (`{"tools": [...]}`, or the
    /// bare array).
    pub fn from_mcp_list(server: &str, result: &Value) -> Vec<Self> {
        result
            .get("tools")
            .unwrap_or(result)
            .as_array()
            .map(|ts| {
                ts.iter()
                    .filter_map(|t| Self::from_mcp(server, t))
                    .collect()
            })
            .unwrap_or_default()
    }
}

/// The text of an MCP `tools/call` result: its `text` content blocks (and
/// embedded text resources) joined by newlines, or its
/// `structuredContent` as JSON when there is no text.
///
/// # Errors
///
/// The text, when the result has `isError: true`.
pub fn call_result_text(result: &Value) -> Result<String, String> {
    let mut parts: Vec<String> = Vec::new();
    for block in result
        .get("content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let text = match block.get("type").and_then(Value::as_str) {
            Some("text") => block.get("text"),
            Some("resource") => block.pointer("/resource/text"),
            _ => None,
        };
        if let Some(t) = text.and_then(Value::as_str) {
            parts.push(t.to_owned());
        }
    }
    if parts.is_empty() {
        if let Some(s) = result.get("structuredContent") {
            parts.push(s.to_string());
        }
    }
    let text = parts.join("\n");
    if result.get("isError").and_then(Value::as_bool) == Some(true) {
        Err(text)
    } else {
        Ok(text)
    }
}

/// How much one exploration may read. The defaults are open-design's.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ExploreBudget {
    /// Connectors read, in the order given.
    pub servers: usize,
    /// Calls per connector.
    pub reads_per_server: usize,
    /// Calls per tool: more than one only with several queries.
    pub reads_per_tool: usize,
    /// Characters kept from one call.
    pub chars_per_source: usize,
    /// Characters kept in all. Exploration stops when they are used up.
    pub chars_total: usize,
}

impl Default for ExploreBudget {
    fn default() -> Self {
        Self {
            servers: 5,
            reads_per_server: 14,
            reads_per_tool: 4,
            chars_per_source: 6000,
            chars_total: 24_000,
        }
    }
}

impl ExploreBudget {
    /// Sets the connector count.
    #[must_use]
    pub fn servers(mut self, n: usize) -> Self {
        self.servers = n;
        self
    }

    /// Sets the calls per connector.
    #[must_use]
    pub fn reads_per_server(mut self, n: usize) -> Self {
        self.reads_per_server = n;
        self
    }

    /// Sets the calls per tool.
    #[must_use]
    pub fn reads_per_tool(mut self, n: usize) -> Self {
        self.reads_per_tool = n;
        self
    }

    /// Sets the characters per call.
    #[must_use]
    pub fn chars_per_source(mut self, n: usize) -> Self {
        self.chars_per_source = n;
        self
    }

    /// Sets the characters in all.
    #[must_use]
    pub fn chars_total(mut self, n: usize) -> Self {
        self.chars_total = n;
        self
    }
}

/// Why a tool is never called.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SkipCause {
    /// Its `readOnlyHint` is false.
    NotReadOnly,
    /// It has no `readOnlyHint`, so it may write.
    NoReadOnlyHint,
    /// A required argument cannot be filled.
    Args {
        /// The field, as a dotted path.
        field: String,
        /// Why.
        reason: String,
    },
}

/// A tool that is never called.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct SkippedTool {
    /// Its connector.
    pub server: String,
    /// Its name.
    pub tool: String,
    /// Why.
    #[serde(flatten)]
    pub cause: SkipCause,
}

/// Why a callable tool, or a whole connector, was not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
#[serde(rename_all = "snake_case")]
pub enum UnreachedReason {
    /// The connector is past `servers`.
    ServerBudget,
    /// Its connector used up `reads_per_server`.
    ServerReads,
    /// `chars_total` was used up first.
    CharBudget,
}

/// A tool (or, with no tool, a connector) the exploration did not reach.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Unreached {
    /// The connector.
    pub server: String,
    /// The tool, or `None` for the whole connector.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    /// Why.
    pub reason: UnreachedReason,
}

/// One call to make.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct PlannedCall {
    /// The connector.
    pub server: String,
    /// The tool.
    pub tool: String,
    /// The arguments.
    pub args: Map<String, Value>,
    /// The tool's [`score`].
    pub score: i64,
}

/// The calls an exploration makes, in order, and the tools it leaves out.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ExplorePlan {
    /// Calls, round-robin across connectors by rank: every connector's best
    /// tool first, then every connector's second best, and so on.
    pub calls: Vec<PlannedCall>,
    /// Tools that are never called.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skipped: Vec<SkippedTool>,
    /// Callable tools and connectors left out by the budget.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unreached: Vec<Unreached>,
}

/// How well `tool` matches `keywords` (lowercase): +10 for each keyword
/// among the words of its name, +3 for each among the words of its
/// description, and −[`ID_PENALTY`] for each required id-like field that
/// `hints` gives no value for.
///
/// ```
/// use cosmos_llm_memory::connector::{score, ArgHints, ConnectorTool};
/// use serde_json::json;
///
/// let list = ConnectorTool::new("t", "list_issues").describe("Recent issues");
/// let get = ConnectorTool::new("t", "get_issue")
///     .schema(json!({"properties": {"issue_id": {"type": "string"}}, "required": ["issue_id"]}));
/// assert_eq!(score(&list, &["list", "recent"], &ArgHints::new()), 13);
/// assert_eq!(score(&get, &["list", "recent"], &ArgHints::new()), -25);
/// ```
pub fn score<S: AsRef<str>>(tool: &ConnectorTool, keywords: &[S], hints: &ArgHints) -> i64 {
    let name = words(&tool.name);
    let description = words(&tool.description);
    let mut s = 0i64;
    for k in keywords {
        let k = k.as_ref().to_lowercase();
        if name.contains(&k) {
            s += 10;
        }
        if description.contains(&k) {
            s += 3;
        }
    }
    let ids = required(&tool.input_schema)
        .iter()
        .filter(|f| id_like(f) && !hints.values.contains_key(*f))
        .count();
    s - ID_PENALTY * ids as i64
}

/// Lowercase words, split at non-alphanumerics and camelCase humps.
fn words(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut prev_lower = false;
    for c in s.chars() {
        if !c.is_alphanumeric() {
            if !cur.is_empty() {
                out.push(std::mem::take(&mut cur));
            }
            prev_lower = false;
            continue;
        }
        if c.is_uppercase() && prev_lower && !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
        prev_lower = c.is_lowercase() || c.is_ascii_digit();
        cur.extend(c.to_lowercase());
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

/// Plans the calls for `tools` under `budget`. A pure function.
///
/// Connectors count in order of first appearance; tools on connectors past
/// `budget.servers` are [`UnreachedReason::ServerBudget`]. A tool is
/// eligible when its `read_only` hint is `true` and its arguments
/// synthesize. Eligible tools are ranked by [`score`] (ties by name). A tool
/// that fills a query field is called once per query in `hints`, up to
/// `reads_per_tool`; any other tool once. A connector's calls stop at
/// `reads_per_server`, and the tools after that are
/// [`UnreachedReason::ServerReads`].
pub fn plan<S: AsRef<str>>(
    tools: &[ConnectorTool],
    budget: &ExploreBudget,
    hints: &ArgHints,
    keywords: &[S],
) -> ExplorePlan {
    let mut out = ExplorePlan::default();
    let mut servers: Vec<&str> = Vec::new();
    for t in tools {
        if !servers.contains(&t.server.as_str()) {
            servers.push(&t.server);
        }
    }
    let mut per_server: Vec<Vec<Vec<PlannedCall>>> = Vec::new();
    for (i, server) in servers.iter().enumerate() {
        let mine = tools.iter().filter(|t| t.server == *server);
        if i >= budget.servers {
            out.unreached.push(Unreached {
                server: (*server).to_owned(),
                tool: None,
                reason: UnreachedReason::ServerBudget,
            });
            continue;
        }
        let mut ranked: Vec<(i64, &ConnectorTool, Map<String, Value>, bool)> = Vec::new();
        for t in mine {
            let skip = |cause| SkippedTool {
                server: t.server.clone(),
                tool: t.name.clone(),
                cause,
            };
            match t.read_only {
                Some(true) => {}
                Some(false) => {
                    out.skipped.push(skip(SkipCause::NotReadOnly));
                    continue;
                }
                None => {
                    out.skipped.push(skip(SkipCause::NoReadOnlyHint));
                    continue;
                }
            }
            match ToolArgSynth::from_schema(&t.input_schema, hints) {
                Synthesized::Args { args, uses_query } => {
                    ranked.push((score(t, keywords, hints), t, args, uses_query));
                }
                Synthesized::Skip { field, reason } => {
                    out.skipped.push(skip(SkipCause::Args { field, reason }));
                }
            }
        }
        ranked.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.name.cmp(&b.1.name)));

        let mut reads = 0usize;
        let mut groups: Vec<Vec<PlannedCall>> = Vec::new();
        for (s, t, args, uses_query) in ranked {
            let room = budget.reads_per_server.saturating_sub(reads);
            if room == 0 || budget.reads_per_tool == 0 {
                out.unreached.push(Unreached {
                    server: t.server.clone(),
                    tool: Some(t.name.clone()),
                    reason: UnreachedReason::ServerReads,
                });
                continue;
            }
            let call = |args| PlannedCall {
                server: t.server.clone(),
                tool: t.name.clone(),
                args,
                score: s,
            };
            let mut group = vec![call(args)];
            if uses_query {
                for q in hints.queries.iter().skip(1) {
                    if group.len() >= budget.reads_per_tool.min(room) {
                        break;
                    }
                    if let Synthesized::Args { args, .. } =
                        ToolArgSynth::from_schema(&t.input_schema, &hints.with_only_query(Some(q)))
                    {
                        group.push(call(args));
                    }
                }
            }
            reads += group.len();
            groups.push(group);
        }
        per_server.push(groups);
    }
    let rounds = per_server.iter().map(Vec::len).max().unwrap_or(0);
    for r in 0..rounds {
        for groups in &per_server {
            if let Some(g) = groups.get(r) {
                out.calls.extend(g.iter().cloned());
            }
        }
    }
    out
}

/// One call's text, as kept.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ExploreSource {
    /// The connector.
    pub server: String,
    /// The tool.
    pub tool: String,
    /// The arguments it was called with.
    pub args: Map<String, Value>,
    /// The text, meta lines removed, cut to the budget. Untrusted.
    pub text: String,
    /// Whether the text was cut.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub truncated: bool,
}

/// A call or a listing that failed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct FailedCall {
    /// The connector.
    pub server: String,
    /// The tool, or `None` when listing the tools failed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    /// The error.
    pub message: String,
}

/// What an exploration read, and what it did not.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct ExploreReport {
    /// [`EXPLORE_REPORT_V`].
    pub v: u32,
    /// The budget that applied.
    pub budget: ExploreBudget,
    /// The text kept, in call order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sources: Vec<ExploreSource>,
    /// Characters kept in all.
    pub chars_used: usize,
    /// Tools never called.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skipped: Vec<SkippedTool>,
    /// Callable tools and connectors not reached, once per tool.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unreached: Vec<Unreached>,
    /// Calls and listings that failed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub failed: Vec<FailedCall>,
    /// Calls that returned nothing once meta lines were removed.
    #[serde(default)]
    pub empty: usize,
    /// Calls dropped for mentioning none of the domain terms.
    #[serde(default)]
    pub off_domain: usize,
}

impl ExploreReport {
    fn new(budget: ExploreBudget) -> Self {
        Self {
            v: EXPLORE_REPORT_V,
            budget,
            sources: Vec::new(),
            chars_used: 0,
            skipped: Vec::new(),
            unreached: Vec::new(),
            failed: Vec::new(),
            empty: 0,
            off_domain: 0,
        }
    }

    /// Whether `server`/`tool` is listed as not reached.
    pub fn is_unreached(&self, server: &str, tool: &str) -> bool {
        self.unreached
            .iter()
            .any(|u| u.server == server && u.tool.as_deref().map_or(true, |t| t == tool))
    }

    /// The sources fenced for a prompt: each in a `<source server tool>`
    /// block, with any `</source` inside the text broken up so a tool
    /// cannot close the fence.
    pub fn render_sources(&self) -> String {
        self.sources
            .iter()
            .map(|s| {
                format!(
                    "<source server=\"{}\" tool=\"{}\">\n{}\n</source>",
                    attr(&s.server),
                    attr(&s.tool),
                    s.text.replace("</source", "<\\/source")
                )
            })
            .collect::<Vec<_>>()
            .join("\n\n")
    }
}

fn attr(s: &str) -> String {
    s.replace(['"', '<', '>'], "")
}

/// A connected tool set, usually an MCP client session. The live half of
/// exploration; everything it returns is data.
pub trait Connector: Send + Sync {
    /// The connector's name, used as [`ConnectorTool::server`].
    fn id(&self) -> String;

    /// Its tools (an MCP `tools/list`; see [`ConnectorTool::from_mcp_list`]).
    fn list_tools(&self) -> BoxFuture<'_, Result<Vec<ConnectorTool>, String>>;

    /// Calls a tool and returns its text (an MCP `tools/call`; see
    /// [`call_result_text`]).
    fn call_tool<'a>(
        &'a self,
        tool: &'a str,
        args: &'a Map<String, Value>,
    ) -> BoxFuture<'a, Result<String, String>>;
}

/// Whether a line is meta text about the result rather than the result:
/// "Found 12 readable items", "Showing 1-10 of 40", "No more results",
/// "next_cursor: …".
pub fn is_meta_line(line: &str) -> bool {
    static META: OnceLock<Regex> = OnceLock::new();
    let re = META.get_or_init(|| {
        Regex::new(
            r"(?ix)^\s*(?:
              (?:found|returned|showing|retrieved|fetched|got|listing)\s+(?:\d+(?:\s*-\s*\d+)?\s+(?:of\s+\d+\s+)?)?(?:readable\s+|matching\s+|total\s+)?(?:items?|results?|records?|entries|documents?|messages?|issues?|pages?|files?)\b.*
            | (?:showing|results?)\s+\d+\s*(?:-|to)\s*\d+\s+of\s+\d+.*
            | no\s+(?:more\s+)?(?:results|items|records|entries|matches)(?:\s+found)?\.?
            | (?:next_?cursor|cursor|next_?page(?:_?token)?|has_?more|page)\s*[:=].*
            )\s*$",
        )
        .expect("the meta-line pattern is valid")
    });
    re.is_match(line)
}

/// Runs reads against connectors under a budget. See the
/// [module docs](super).
pub struct Explore {
    connectors: Vec<Arc<dyn Connector>>,
    budget: ExploreBudget,
    hints: ArgHints,
    keywords: Vec<String>,
    domain: Vec<String>,
    drop_lines: Vec<Regex>,
}

impl std::fmt::Debug for Explore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Explore")
            .field("connectors", &self.connectors.len())
            .field("budget", &self.budget)
            .field("hints", &self.hints)
            .field("keywords", &self.keywords)
            .field("domain", &self.domain)
            .finish_non_exhaustive()
    }
}

impl Explore {
    /// An exploration of `connectors`, in order, under `budget`, with no
    /// hints and [`DEFAULT_KEYWORDS`].
    pub fn new(connectors: Vec<Arc<dyn Connector>>, budget: ExploreBudget) -> Self {
        Self {
            connectors,
            budget,
            hints: ArgHints::default(),
            keywords: DEFAULT_KEYWORDS.iter().map(|k| (*k).to_owned()).collect(),
            domain: Vec::new(),
            drop_lines: Vec::new(),
        }
    }

    /// Sets the argument hints.
    #[must_use]
    pub fn hints(mut self, hints: ArgHints) -> Self {
        self.hints = hints;
        self
    }

    /// Sets the ranking keywords.
    #[must_use]
    pub fn keywords<I, S>(mut self, keywords: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.keywords = keywords.into_iter().map(Into::into).collect();
        self
    }

    /// Keeps only sources that mention at least one of `terms`
    /// (case-insensitive). With none, every source is on-domain.
    #[must_use]
    pub fn domain<I, S>(mut self, terms: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.domain = terms.into_iter().map(|t| t.into().to_lowercase()).collect();
        self
    }

    /// Also drops lines matching `pattern`, after [`is_meta_line`].
    #[must_use]
    pub fn drop_lines(mut self, pattern: Regex) -> Self {
        self.drop_lines.push(pattern);
        self
    }

    /// Lists the tools of the first `servers` connectors, [`plan`]s, and
    /// makes the calls in order until `chars_total` is used up. Never
    /// fails: a listing or a call that errors is a [`FailedCall`].
    pub async fn run(&self) -> ExploreReport {
        let mut report = ExploreReport::new(self.budget);
        let mut tools = Vec::new();
        let mut live: Vec<(String, &Arc<dyn Connector>)> = Vec::new();
        for (i, c) in self.connectors.iter().enumerate() {
            let id = c.id();
            if i >= self.budget.servers {
                report.unreached.push(Unreached {
                    server: id,
                    tool: None,
                    reason: UnreachedReason::ServerBudget,
                });
                continue;
            }
            match c.list_tools().await {
                Ok(ts) => tools.extend(ts.into_iter().map(|mut t| {
                    t.server.clone_from(&id);
                    t
                })),
                Err(message) => report.failed.push(FailedCall {
                    server: id.clone(),
                    tool: None,
                    message,
                }),
            }
            live.push((id, c));
        }
        let plan = plan(&tools, &self.budget, &self.hints, &self.keywords);
        report.skipped = plan.skipped;
        report.unreached.extend(plan.unreached);

        for call in plan.calls {
            let remaining = self.budget.chars_total.saturating_sub(report.chars_used);
            if remaining == 0 {
                if !report.is_unreached(&call.server, &call.tool) {
                    report.unreached.push(Unreached {
                        server: call.server,
                        tool: Some(call.tool),
                        reason: UnreachedReason::CharBudget,
                    });
                }
                continue;
            }
            let Some((_, connector)) = live.iter().find(|(id, _)| *id == call.server) else {
                continue;
            };
            let text = match connector.call_tool(&call.tool, &call.args).await {
                Ok(t) => t,
                Err(message) => {
                    report.failed.push(FailedCall {
                        server: call.server,
                        tool: Some(call.tool),
                        message,
                    });
                    continue;
                }
            };
            let clean = self.clean(&text);
            if clean.is_empty() {
                report.empty += 1;
                continue;
            }
            if !self.on_domain(&clean) {
                report.off_domain += 1;
                continue;
            }
            let cap = self.budget.chars_per_source.min(remaining);
            let kept: String = clean.chars().take(cap).collect();
            let truncated = kept.len() < clean.len();
            report.chars_used += kept.chars().count();
            report.sources.push(ExploreSource {
                server: call.server,
                tool: call.tool,
                args: call.args,
                text: kept,
                truncated,
            });
        }
        report
    }

    fn clean(&self, text: &str) -> String {
        text.lines()
            .filter(|l| !is_meta_line(l) && !self.drop_lines.iter().any(|re| re.is_match(l)))
            .collect::<Vec<_>>()
            .join("\n")
            .trim()
            .to_owned()
    }

    fn on_domain(&self, text: &str) -> bool {
        if self.domain.is_empty() {
            return true;
        }
        let lower = text.to_lowercase();
        self.domain.iter().any(|t| lower.contains(t.as_str()))
    }
}
