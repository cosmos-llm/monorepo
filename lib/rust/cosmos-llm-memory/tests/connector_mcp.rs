//! Exploring a real MCP server (`cosmos-llm-backend`'s `ToolServer`, over an
//! in-memory pipe) and extracting memory from what it read, with a mock
//! model.

#![cfg(feature = "extract")]

use std::sync::Arc;

use cosmos_llm::providers::mock::MockProvider;
use cosmos_llm::{Choice, Client, CompletionResponse};
use cosmos_llm_backend::mcp::ToolServer;
use cosmos_llm_memory::connector::{
    call_result_text, ArgHints, BoxFuture, Connector, ConnectorMemory, ConnectorTool, Explore,
    ExploreBudget, ExploreReport, SkipCause,
};
use cosmos_llm_memory::extract::{AttemptOutcome, ExtractMode, FailureKind, SkipReason};
use cosmos_llm_memory::{MemoryConfig, MemorySource, MemoryStore, VfsStore};
use cosmos_llm_tool::{AllowAll, ParameterType, Registry, ToolDefinition};
use serde_json::{json, Map, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

fn registry() -> Arc<Registry> {
    let mut r = Registry::new();
    r.register(
        ToolDefinition::new("list_projects")
            .description("Recent projects")
            .param("limit", ParameterType::Integer, false, "how many")
            .read_only(true)
            .handler(|p| {
                assert_eq!(p["limit"], 10, "the synthesized limit");
                Ok(json!(
                    "Found 2 readable items\nLedger migration (owner: payments)\nRefund flow v2"
                ))
            }),
    );
    r.register(
        ToolDefinition::new("get_project")
            .param("project_id", ParameterType::String, true, "which")
            .read_only(true)
            .handler(|_| Ok(json!("never called"))),
    );
    r.register(
        ToolDefinition::new("delete_project")
            .destructive(true)
            .handler(|_| Ok(json!("deleted"))),
    );
    Arc::new(r)
}

/// An MCP client that opens one session per request.
struct McpPipe {
    server: ToolServer,
}

impl McpPipe {
    async fn request(&self, method: &str, params: Value) -> Result<Value, String> {
        let (client, server_end) = tokio::io::duplex(64 * 1024);
        let (sr, sw) = tokio::io::split(server_end);
        let s = self.server.clone();
        let task = tokio::spawn(async move { s.serve(sr, sw).await });
        let (cr, mut cw) = tokio::io::split(client);
        let msgs = [
            json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
            json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            json!({"jsonrpc": "2.0", "id": 2, "method": method, "params": params}),
        ];
        for m in msgs {
            cw.write_all(format!("{m}\n").as_bytes())
                .await
                .map_err(|e| e.to_string())?;
        }
        cw.shutdown().await.map_err(|e| e.to_string())?;
        let mut lines = BufReader::new(cr).lines();
        let mut answer = None;
        while let Some(l) = lines.next_line().await.map_err(|e| e.to_string())? {
            let v: Value = serde_json::from_str(&l).map_err(|e| e.to_string())?;
            if v["id"] == 2 {
                answer = Some(v);
            }
        }
        task.await
            .map_err(|e| e.to_string())?
            .map_err(|e| e.to_string())?;
        let v = answer.ok_or("no answer")?;
        match v.get("result") {
            Some(r) => Ok(r.clone()),
            None => Err(v["error"].to_string()),
        }
    }
}

impl Connector for McpPipe {
    fn id(&self) -> String {
        "projects".into()
    }

    fn list_tools(&self) -> BoxFuture<'_, Result<Vec<ConnectorTool>, String>> {
        Box::pin(async move {
            let r = self.request("tools/list", json!({})).await?;
            Ok(ConnectorTool::from_mcp_list(&self.id(), &r))
        })
    }

    fn call_tool<'a>(
        &'a self,
        tool: &'a str,
        args: &'a Map<String, Value>,
    ) -> BoxFuture<'a, Result<String, String>> {
        Box::pin(async move {
            let r = self
                .request("tools/call", json!({"name": tool, "arguments": args}))
                .await?;
            call_result_text(&r)
        })
    }
}

async fn explore() -> ExploreReport {
    let pipe = Arc::new(McpPipe {
        server: ToolServer::new(registry(), Arc::new(AllowAll)),
    });
    Explore::new(vec![pipe], ExploreBudget::default())
        .hints(ArgHints::new())
        .run()
        .await
}

#[tokio::test(flavor = "multi_thread")]
async fn explores_only_the_read_only_tools_of_an_mcp_server() {
    let report = explore().await;
    assert_eq!(report.sources.len(), 1, "{report:?}");
    assert_eq!(report.sources[0].tool, "list_projects");
    assert_eq!(
        report.sources[0].text,
        "Ledger migration (owner: payments)\nRefund flow v2"
    );
    let skipped: Vec<(&str, &SkipCause)> = report
        .skipped
        .iter()
        .map(|s| (s.tool.as_str(), &s.cause))
        .collect();
    assert_eq!(skipped.len(), 2);
    assert!(skipped.contains(&("delete_project", &SkipCause::NotReadOnly)));
    assert!(skipped
        .iter()
        .any(|(t, c)| *t == "get_project" && matches!(c, SkipCause::Args { .. })));
}

fn model(mock: MockProvider) -> Arc<Client> {
    Arc::new(Client::from_provider(Box::new(mock)).with_model("mock"))
}

#[tokio::test(flavor = "multi_thread")]
async fn connector_memory_writes_entries_with_source_connector() {
    let report = explore().await;
    let reply = json!({"entries": [
        {"type": "project", "name": "Ledger migration", "description": "payments project", "body": "The payments team is migrating the ledger."},
        {"type": "feedback", "name": "Tabs", "body": "not from tool data"}
    ]})
    .to_string();
    let mut store = VfsStore::in_memory("memory");
    store
        .set_config(&MemoryConfig::default().with_write(true))
        .unwrap();
    let a = ConnectorMemory::new(model(MockProvider::new().respond(reply)))
        .mode(ExtractMode::Write)
        .extract(&mut store, &report)
        .await;
    assert_eq!(a.sources, 1);
    assert_eq!(a.written(), ["project_ledger_migration"]);
    let AttemptOutcome::Succeeded { dropped, .. } = &a.outcome else {
        panic!("{a:?}")
    };
    assert_eq!(dropped.invalid, 1, "feedback is not a connector kind");
    let e = store.get("project_ledger_migration").unwrap().unwrap();
    assert_eq!(e.source, Some(MemorySource::Connector));
}

#[tokio::test(flavor = "multi_thread")]
async fn connector_memory_skips_empty_reports_and_fails_on_truncation() {
    let empty: ExploreReport = serde_json::from_value(json!({
        "v": 1, "budget": ExploreBudget::default(), "chars_used": 0}))
    .unwrap();
    let mut store = VfsStore::in_memory("memory");
    let m = ConnectorMemory::new(model(MockProvider::new()));
    assert_eq!(
        m.extract(&mut store, &empty).await.outcome,
        AttemptOutcome::Skipped {
            reason: SkipReason::NoSources
        }
    );

    let cut = CompletionResponse {
        id: None,
        model: None,
        choices: vec![Choice {
            index: 0,
            message: cosmos_llm::Message::assistant(r#"{"entries": []}"#),
            finish_reason: Some("length".into()),
            tool_calls: vec![],
        }],
        usage: None,
        route: None,
    };
    let a = ConnectorMemory::new(model(MockProvider::new().respond_with(cut)))
        .extract(&mut store, &explore().await)
        .await;
    assert!(matches!(
        a.outcome,
        AttemptOutcome::Failed {
            failure: FailureKind::Truncated,
            ..
        }
    ));
}
