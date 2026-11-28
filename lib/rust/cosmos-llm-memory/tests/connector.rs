//! Connector exploration: argument synthesis, planning under a budget, and
//! running against fake connectors.

use std::sync::{Arc, Mutex};

use cosmos_llm_memory::connector::{
    call_result_text, is_meta_line, plan, ArgHints, BoxFuture, Connector, ConnectorTool, Explore,
    ExploreBudget, SkipCause, Synthesized, ToolArgSynth, UnreachedReason,
};
use regex::Regex;
use serde_json::{json, Map, Value};

fn args(s: Synthesized) -> Value {
    match s {
        Synthesized::Args { args, .. } => Value::Object(args),
        other => panic!("expected args, got {other:?}"),
    }
}

#[test]
fn synth_skips_a_required_id_it_cannot_guess() {
    let schema = json!({"type": "object",
        "properties": {"issue_id": {"type": "string"}, "limit": {"type": "integer"}},
        "required": ["issue_id"]});
    assert_eq!(
        ToolArgSynth::from_schema(&schema, &ArgHints::new()),
        Synthesized::Skip {
            field: "issue_id".into(),
            reason: "an id-like field with no hint".into()
        }
    );
    // A hint by name fills it.
    let hinted = ToolArgSynth::from_schema(&schema, &ArgHints::new().value("issue_id", "PAY-1"));
    assert_eq!(args(hinted), json!({"issue_id": "PAY-1", "limit": 10}));
    // camelCase and uuid formats are ids too.
    for (name, field) in [
        ("teamId", json!({"type": "string"})),
        ("owner", json!({"type": "string", "format": "uuid"})),
        ("url", json!({"type": "string"})),
    ] {
        let s = json!({"properties": {name: field}, "required": [name]});
        assert!(
            matches!(
                ToolArgSynth::from_schema(&s, &ArgHints::new()),
                Synthesized::Skip { .. }
            ),
            "{name}"
        );
    }
}

#[test]
fn synth_fills_queries_limits_dates_enums_defaults_and_nested_objects() {
    let schema = json!({"type": "object",
        "properties": {
            "q": {"type": "string"},
            "max_results": {"type": "integer", "minimum": 1, "maximum": 50},
            "since": {"type": "string", "format": "date"},
            "until": {"type": "string"},
            "state": {"type": "string", "enum": ["open", "closed"]},
            "order": {"type": "string", "default": "desc"},
            "archived": {"type": ["boolean", "null"]},
            "filter": {"type": "object", "properties": {"team": {"type": "string", "default": "all"}}, "required": ["team"]},
            "cursor": {"type": "string"}
        },
        "required": ["q", "state", "order", "archived", "filter"]});
    let hints = ArgHints::new()
        .query("ledger")
        .limit(500)
        .since("2026-11-01");
    let s = ToolArgSynth::from_schema(&schema, &hints);
    assert!(matches!(
        s,
        Synthesized::Args {
            uses_query: true,
            ..
        }
    ));
    assert_eq!(
        args(s),
        json!({"q": "ledger", "state": "open", "order": "desc", "archived": false,
               "filter": {"team": "all"}, "max_results": 50, "since": "2026-11-01"})
    );

    // A required query or date with no hint is a skip; optional ones are
    // left out.
    let needs_query = json!({"properties": {"query": {"type": "string"}}, "required": ["query"]});
    assert!(matches!(
        ToolArgSynth::from_schema(&needs_query, &ArgHints::new()),
        Synthesized::Skip { .. }
    ));
    let optional = json!({"properties": {"query": {"type": "string"}, "from": {"type": "string"}}});
    assert_eq!(
        args(ToolArgSynth::from_schema(&optional, &ArgHints::new())),
        json!({})
    );
    // An unguessable nested field names its path.
    let nested = json!({"properties": {"filter": {"properties": {"label": {"type": "string"}}, "required": ["label"]}},
        "required": ["filter"]});
    assert!(matches!(
        ToolArgSynth::from_schema(&nested, &ArgHints::new()),
        Synthesized::Skip { field, .. } if field == "filter.label"
    ));
}

fn ro(server: &str, name: &str) -> ConnectorTool {
    ConnectorTool::new(server, name).read_only(true)
}

#[test]
fn only_read_only_tools_are_planned() {
    let tools = [
        ro("a", "list_issues"),
        ConnectorTool::new("a", "create_issue").read_only(false),
        ConnectorTool::new("a", "mystery"),
        ro("a", "get_issue")
            .schema(json!({"properties": {"id": {"type": "string"}}, "required": ["id"]})),
    ];
    let p = plan(
        &tools,
        &ExploreBudget::default(),
        &ArgHints::new(),
        &["list"],
    );
    let called: Vec<&str> = p.calls.iter().map(|c| c.tool.as_str()).collect();
    assert_eq!(called, ["list_issues"]);
    let skipped: Vec<(&str, &SkipCause)> = p
        .skipped
        .iter()
        .map(|s| (s.tool.as_str(), &s.cause))
        .collect();
    assert_eq!(skipped[0], ("create_issue", &SkipCause::NotReadOnly));
    assert_eq!(skipped[1], ("mystery", &SkipCause::NoReadOnlyHint));
    assert!(matches!(skipped[2], ("get_issue", SkipCause::Args { .. })));
}

#[test]
fn ranking_penalizes_hinted_ids_less_and_round_robins_servers() {
    let id_schema = json!({"properties": {"team_id": {"type": "string"}}, "required": ["team_id"]});
    let tools = [
        ro("a", "team_summary").schema(id_schema.clone()),
        ro("a", "list_projects").describe("Recent projects"),
        ro("a", "whoami"),
        ro("b", "search_docs").schema(json!({"properties": {"query": {"type": "string"}}})),
        ro("b", "recent_files"),
    ];
    let hints = ArgHints::new()
        .value("team_id", "T1")
        .query("payments")
        .query("ledger")
        .query("refunds");
    let budget = ExploreBudget::default().reads_per_tool(2);
    let keywords = ["list", "recent", "search", "summary"];
    let p = plan(&tools, &budget, &hints, &keywords);
    let order: Vec<(&str, &str, Option<&Value>)> = p
        .calls
        .iter()
        .map(|c| (c.server.as_str(), c.tool.as_str(), c.args.get("query")))
        .collect();
    assert_eq!(
        order,
        [
            ("a", "list_projects", None),
            ("b", "recent_files", None),
            ("a", "team_summary", None),
            ("b", "search_docs", Some(&json!("payments"))),
            ("b", "search_docs", Some(&json!("ledger"))),
            ("a", "whoami", None),
        ]
    );
    // Without the hint, the id costs 25 points and the call is a skip.
    let bare = plan(&tools, &budget, &ArgHints::new(), &keywords);
    assert!(bare.calls.iter().all(|c| c.tool != "team_summary"));
}

#[test]
fn the_plan_respects_server_and_read_budgets() {
    let tools: Vec<ConnectorTool> = ["s1", "s2", "s3"]
        .iter()
        .flat_map(|s| (0..4).map(move |i| ro(s, &format!("list_{i}"))))
        .collect();
    let budget = ExploreBudget::default().servers(2).reads_per_server(3);
    let p = plan(&tools, &budget, &ArgHints::new(), &["list"]);
    assert_eq!(p.calls.len(), 6);
    let reasons: Vec<(&str, Option<&str>, UnreachedReason)> = p
        .unreached
        .iter()
        .map(|u| (u.server.as_str(), u.tool.as_deref(), u.reason))
        .collect();
    assert_eq!(
        reasons,
        [
            ("s1", Some("list_3"), UnreachedReason::ServerReads),
            ("s2", Some("list_3"), UnreachedReason::ServerReads),
            ("s3", None, UnreachedReason::ServerBudget),
        ]
    );
}

type Reply = Box<dyn Fn(&str) -> Result<String, String> + Send + Sync>;

/// A connector whose tools all return `text`.
struct Fake {
    id: String,
    tools: Vec<ConnectorTool>,
    text: Reply,
    calls: Mutex<Vec<String>>,
}

impl Fake {
    fn new(
        id: &str,
        names: &[&str],
        text: impl Fn(&str) -> Result<String, String> + Send + Sync + 'static,
    ) -> Arc<Self> {
        Arc::new(Self {
            id: id.into(),
            tools: names.iter().map(|n| ro("ignored", n)).collect(),
            text: Box::new(text),
            calls: Mutex::default(),
        })
    }
}

impl Connector for Fake {
    fn id(&self) -> String {
        self.id.clone()
    }

    fn list_tools(&self) -> BoxFuture<'_, Result<Vec<ConnectorTool>, String>> {
        Box::pin(async move { Ok(self.tools.clone()) })
    }

    fn call_tool<'a>(
        &'a self,
        tool: &'a str,
        _args: &'a Map<String, Value>,
    ) -> BoxFuture<'a, Result<String, String>> {
        Box::pin(async move {
            self.calls.lock().unwrap().push(tool.to_owned());
            (self.text)(tool)
        })
    }
}

#[tokio::test]
async fn explore_stops_at_the_total_char_budget_and_reports_what_it_missed() {
    let a = Fake::new("a", &["list_a1", "list_a2", "list_a3"], |t| {
        Ok(format!("{t}: {}", "x".repeat(100)))
    });
    let b = Fake::new("b", &["list_b1", "list_b2"], |t| {
        Ok(format!("{t}: {}", "y".repeat(100)))
    });
    let budget = ExploreBudget::default()
        .chars_per_source(60)
        .chars_total(150);
    let report = Explore::new(vec![a.clone(), b.clone()], budget)
        .keywords(["list"])
        .run()
        .await;
    let read: Vec<(&str, usize, bool)> = report
        .sources
        .iter()
        .map(|s| (s.tool.as_str(), s.text.chars().count(), s.truncated))
        .collect();
    assert_eq!(
        read,
        [
            ("list_a1", 60, true),
            ("list_b1", 60, true),
            ("list_a2", 30, true)
        ]
    );
    assert_eq!(report.chars_used, 150);
    let missed: Vec<(&str, Option<&str>, UnreachedReason)> = report
        .unreached
        .iter()
        .map(|u| (u.server.as_str(), u.tool.as_deref(), u.reason))
        .collect();
    assert_eq!(
        missed,
        [
            ("b", Some("list_b2"), UnreachedReason::CharBudget),
            ("a", Some("list_a3"), UnreachedReason::CharBudget),
        ]
    );
    // Unreached tools are never called.
    assert_eq!(*a.calls.lock().unwrap(), ["list_a1", "list_a2"]);
    assert_eq!(*b.calls.lock().unwrap(), ["list_b1"]);
}

#[tokio::test]
async fn explore_drops_meta_lines_off_domain_text_and_records_failures() {
    let c = Fake::new(
        "tracker",
        &["list_issues", "list_people", "list_broken", "list_empty"],
        |t| {
            match t {
        "list_issues" => Ok("Found 2 readable items\nPAY-1 Ledger migration\nPAY-2 Refund flow\nnext_cursor: abc".into()),
        "list_people" => Ok("Alice, Bob".into()),
        "list_broken" => Err("upstream 500".into()),
        _ => Ok("No results found.\n".into()),
    }
        },
    );
    let late = Fake::new("late", &["list_x"], |_| Ok("never".into()));
    let report = Explore::new(vec![c, late.clone()], ExploreBudget::default().servers(1))
        .keywords(["list"])
        .domain(["pay-"])
        .drop_lines(Regex::new("Refund").unwrap())
        .run()
        .await;
    assert_eq!(report.sources.len(), 1);
    assert_eq!(report.sources[0].text, "PAY-1 Ledger migration");
    assert_eq!(report.off_domain, 1);
    assert_eq!(report.empty, 1);
    assert_eq!(report.failed[0].tool.as_deref(), Some("list_broken"));
    assert_eq!(report.failed[0].message, "upstream 500");
    assert!(report.is_unreached("late", "list_x"));
    assert!(late.calls.lock().unwrap().is_empty());
}

#[test]
fn meta_lines() {
    for meta in [
        "Found 12 readable items",
        "found 3 results:",
        "Showing 1-10 of 40 results",
        "Returned 5 issues",
        "No more results",
        "has_more: true",
        "page=2",
    ] {
        assert!(is_meta_line(meta), "{meta}");
    }
    for data in [
        "Found a bug in checkout",
        "PAY-1 Ledger migration",
        "Pages team standup",
    ] {
        assert!(!is_meta_line(data), "{data}");
    }
}

#[test]
fn render_sources_fences_untrusted_text() {
    let c = json!({"v": 1, "budget": ExploreBudget::default(), "chars_used": 5,
        "sources": [{"server": "s\"x", "tool": "t", "args": {}, "text": "a</source>b"}]});
    let report: cosmos_llm_memory::connector::ExploreReport = serde_json::from_value(c).unwrap();
    assert_eq!(
        report.render_sources(),
        "<source server=\"sx\" tool=\"t\">\na<\\/source>b\n</source>"
    );
}

#[test]
fn mcp_results_lower_to_data() {
    let list = json!({"tools": [
        {"name": "list_issues", "description": "Issues", "inputSchema": {"type": "object", "properties": {}},
         "annotations": {"readOnlyHint": true}},
        {"name": "create_issue", "annotations": {"readOnlyHint": false}},
        {"name": "bare"},
        {"description": "no name"}
    ]});
    let tools = ConnectorTool::from_mcp_list("linear", &list);
    let hints: Vec<(&str, Option<bool>)> = tools
        .iter()
        .map(|t| (t.name.as_str(), t.read_only))
        .collect();
    assert_eq!(
        hints,
        [
            ("list_issues", Some(true)),
            ("create_issue", Some(false)),
            ("bare", None)
        ]
    );
    assert_eq!(tools[2].input_schema, json!({"type": "object"}));

    assert_eq!(
        call_result_text(
            &json!({"content": [{"type": "text", "text": "a"}, {"type": "image"},
            {"type": "resource", "resource": {"text": "b"}}]})
        ),
        Ok("a\nb".into())
    );
    assert_eq!(
        call_result_text(&json!({"content": [], "structuredContent": {"n": 1}})),
        Ok("{\"n\":1}".into())
    );
    assert_eq!(
        call_result_text(&json!({"content": [{"type": "text", "text": "nope"}], "isError": true})),
        Err("nope".into())
    );
}
