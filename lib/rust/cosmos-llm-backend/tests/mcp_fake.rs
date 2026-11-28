//! Our tools, served over MCP to fake foreign agents (`-1132`).
//!
//! This test binary is also the agent: run with `FAKE_MCP_AGENT` set to
//! `acp` it speaks ACP, and set to `claude` it acts as Claude Code's `-p`
//! mode. Either way it finds our server in the config it was handed
//! (`session/new.mcpServers` or `.mcp.json`), starts the relay the way a
//! real agent starts an MCP server, and calls our tools through it. It has
//! no harness, so nothing else is printed on stdout.

use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use cosmos_llm_backend::mcp::{McpServerSpec, ServerHandle, ToolServer, CLAUDE_MCP_FILE};
use cosmos_llm_backend::{run, BackendSpec, Detected, Posture, Registry, RunOptions, Turn};
use cosmos_llm_observe::events::EventRedactor;
use cosmos_llm_observe::trace::TraceBuilder;
use cosmos_llm_observe::{Exporter, JsonlExporter, PayloadPolicy, Redactor};
use cosmos_llm_tool::{
    AgentEvent, ApprovalRequest, Decision, FnApprover, ParameterType, ToolDefinition, ToolOrigin,
};
use serde_json::{json, Value};
use tokio::sync::mpsc;

// ------------------------------------------------------------ the MCP client

/// A scripted MCP client on a spawned stdio server.
struct McpClient {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    next: u64,
}

impl McpClient {
    /// Starts a server from its config entry: `command`, `args`, and `env`
    /// as a map (`.mcp.json`) or a list of `{name, value}` (ACP).
    fn start(entry: &Value) -> Self {
        let mut cmd = Command::new(entry["command"].as_str().unwrap());
        for a in entry["args"].as_array().into_iter().flatten() {
            cmd.arg(a.as_str().unwrap());
        }
        match &entry["env"] {
            Value::Object(map) => {
                for (k, v) in map {
                    cmd.env(k, v.as_str().unwrap());
                }
            }
            Value::Array(list) => {
                for p in list {
                    cmd.env(p["name"].as_str().unwrap(), p["value"].as_str().unwrap());
                }
            }
            _ => {}
        }
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        Self {
            stdin: child.stdin.take(),
            stdout: BufReader::new(child.stdout.take().unwrap()),
            child,
            next: 0,
        }
    }

    fn request(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let msg = json!({"jsonrpc": "2.0", "id": self.next, "method": method, "params": params});
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{msg}").unwrap();
        stdin.flush().unwrap();
        let mut line = String::new();
        self.stdout.read_line(&mut line).unwrap();
        let v: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["id"], json!(self.next));
        v
    }

    /// initialize, tools/list, then a `tools/call` per call; returns the
    /// tool names and each call's first text and error flag.
    fn script(entry: &Value, calls: &[(&str, Value)]) -> (Vec<String>, Vec<(String, bool)>) {
        let mut c = Self::start(entry);
        let init = c.request(
            "initialize",
            json!({"protocolVersion": "2025-06-18", "capabilities": {},
                   "clientInfo": {"name": "fake", "version": "0"}}),
        );
        assert_eq!(
            init["result"]["capabilities"]["tools"]["listChanged"],
            false
        );
        let stdin = c.stdin.as_mut().unwrap();
        writeln!(
            stdin,
            "{}",
            json!({"jsonrpc": "2.0", "method": "notifications/initialized"})
        )
        .unwrap();
        let list = c.request("tools/list", json!({}));
        let names = list["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_owned())
            .collect();
        let mut results = Vec::new();
        for (name, args) in calls {
            let r = c.request("tools/call", json!({"name": name, "arguments": args}));
            results.push((
                r["result"]["content"][0]["text"]
                    .as_str()
                    .unwrap()
                    .to_owned(),
                r["result"]["isError"].as_bool().unwrap(),
            ));
        }
        drop(c.stdin.take());
        c.child.wait().unwrap();
        (names, results)
    }
}

fn calls() -> Vec<(&'static str, Value)> {
    vec![("echo", json!({"text": "hello"})), ("paint", json!({}))]
}

fn report(names: &[String], results: &[(String, bool)], token: &str) -> String {
    let results: Vec<String> = results
        .iter()
        .map(|(t, e)| format!("{t}{}", if *e { "!" } else { "" }))
        .collect();
    format!(
        "tools={} results={} token={token}",
        names.join(","),
        results.join("|")
    )
}

fn token_of(entry: &Value) -> String {
    match &entry["env"] {
        Value::Object(m) => m["COSMOS_MCP_TOKEN"].as_str().unwrap().to_owned(),
        Value::Array(l) => l.iter().find(|p| p["name"] == "COSMOS_MCP_TOKEN").unwrap()["value"]
            .as_str()
            .unwrap()
            .to_owned(),
        _ => panic!("no env"),
    }
}

// ------------------------------------------------------------ the agents

fn send(v: &Value) {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{v}").unwrap();
    out.flush().unwrap();
}

/// A fake ACP agent that calls our tools during its prompt.
fn acp_agent() {
    let mut servers = Value::Null;
    for line in std::io::stdin().lock().lines() {
        let msg: Value = serde_json::from_str(&line.unwrap()).unwrap();
        let id = msg["id"].clone();
        match msg["method"].as_str().unwrap_or("") {
            "initialize" => send(&json!({"jsonrpc": "2.0", "id": id, "result": {
                "protocolVersion": 1, "agentCapabilities": {"loadSession": false}}})),
            "session/new" => {
                servers = msg["params"]["mcpServers"].clone();
                send(&json!({"jsonrpc": "2.0", "id": id, "result": {"sessionId": "s1"}}));
            }
            "session/prompt" => {
                let list = servers.as_array().unwrap();
                let names: Vec<&str> = list.iter().map(|s| s["name"].as_str().unwrap()).collect();
                let host = list.iter().find(|s| s["name"] == "cosmos").unwrap();
                let (tools, results) = McpClient::script(host, &calls());
                let text = format!(
                    "servers={} {}",
                    names.join(","),
                    report(&tools, &results, &token_of(host))
                );
                send(
                    &json!({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "s1",
                    "update": {"sessionUpdate": "agent_message_chunk",
                               "content": {"type": "text", "text": text}}}}),
                );
                send(&json!({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}}));
            }
            _ => {}
        }
    }
}

/// A fake `claude -p`: reads `.mcp.json` from its working directory.
fn claude_agent() {
    let mut prompt = String::new();
    std::io::Read::read_to_string(&mut std::io::stdin(), &mut prompt).unwrap();
    let config: Value =
        serde_json::from_str(&std::fs::read_to_string(CLAUDE_MCP_FILE).unwrap()).unwrap();
    let servers = config["mcpServers"].as_object().unwrap();
    let mut names: Vec<&str> = servers.keys().map(String::as_str).collect();
    names.sort_unstable();
    let host = &servers["cosmos"];
    assert_eq!(host["type"], "stdio");
    let (tools, results) = McpClient::script(host, &calls());
    let text = format!(
        "servers={} {}",
        names.join(","),
        report(&tools, &results, &token_of(host))
    );
    send(&json!({"type": "system", "subtype": "init", "session_id": "c1", "model": "fake"}));
    send(&json!({"type": "assistant", "message": {"id": "m1",
        "content": [{"type": "text", "text": text}], "stop_reason": null}}));
    send(
        &json!({"type": "result", "subtype": "success", "is_error": false,
        "usage": {"input_tokens": 1, "output_tokens": 1}}),
    );
}

// ------------------------------------------------------------ the host

fn registry() -> Arc<cosmos_llm_tool::Registry> {
    let mut r = cosmos_llm_tool::Registry::new();
    r.register(
        ToolDefinition::new("echo")
            .param("text", ParameterType::String, true, "what to echo")
            .read_only(true)
            .handler(|p| Ok(json!(format!("echo:{}", p["text"].as_str().unwrap_or(""))))),
    );
    r.register(
        ToolDefinition::new("paint")
            .destructive(true)
            .handler(|_| Ok(json!("painted"))),
    );
    Arc::new(r)
}

struct Host {
    server: ToolServer,
    handle: ServerHandle,
}

/// A server whose approver allows reads and denies anything destructive.
async fn host(backend: &str, tx: mpsc::Sender<AgentEvent>) -> Host {
    let approver = FnApprover::new(|r: &ApprovalRequest| {
        if r.hints.destructive {
            Decision::deny("not today")
        } else {
            Decision::Allow
        }
    });
    let server = ToolServer::new(registry(), Arc::new(approver))
        .backend(backend)
        .events(tx);
    let handle = server.listen().await.unwrap();
    Host { server, handle }
}

fn relay() -> &'static str {
    env!("CARGO_BIN_EXE_cosmos-llm-mcp-relay")
}

async fn collect(mut rx: mpsc::Receiver<AgentEvent>) -> Vec<AgentEvent> {
    let mut out = Vec::new();
    while let Some(e) = rx.recv().await {
        out.push(e);
    }
    out
}

fn text(events: &[AgentEvent]) -> String {
    events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::TextDelta { text } => Some(text.as_str()),
            _ => None,
        })
        .collect()
}

/// Runs `spec` with our server in the bundle, plus `extra` servers.
async fn go(
    spec: &BackendSpec,
    dir: &Path,
    posture: Posture,
    extra: Vec<McpServerSpec>,
) -> (Vec<AgentEvent>, String) {
    let (tx, rx) = mpsc::channel(256);
    let collector = tokio::spawn(collect(rx));
    let Host { server, handle } = host(&spec.id, tx.clone()).await;
    let mut bundle = handle.bundle(relay(), Vec::<String>::new());
    for s in extra {
        bundle = bundle.server(s);
    }
    let turn = Turn::new("use the tools", dir)
        .posture(posture)
        .tools(bundle);
    let exe = std::env::current_exe().unwrap();
    let outcome = run(
        spec,
        &Detected::assume(&spec.id, exe),
        &turn,
        RunOptions::default(),
        tx,
    )
    .await
    .unwrap();
    assert!(outcome.completed && !outcome.failed, "{outcome:?}");
    let token = handle.token().to_owned();
    drop(handle);
    drop(server);
    let events = tokio::time::timeout(Duration::from_secs(5), collector)
        .await
        .expect("every sender was dropped")
        .unwrap();
    (events, token)
}

fn acp_spec() -> BackendSpec {
    let s: BackendSpec = serde_json::from_value(json!({
        "id": "fake-acp",
        "bins": ["fake-acp"],
        "args": [],
        "prompt_delivery": {"methods": ["protocol"]},
        "stream_format": "acp_json_rpc",
        "approvals": "routed",
        "mcp_injection": "acp_merge",
        "env": {"FAKE_MCP_AGENT": "acp"}
    }))
    .unwrap();
    s.validate().unwrap();
    s
}

fn claude_spec() -> BackendSpec {
    let mut s = Registry::builtin().get("claude").unwrap().clone();
    s.env.insert("FAKE_MCP_AGENT".into(), "claude".into());
    s
}

/// The served calls were approved by our approver, and the agent saw the
/// results: the allowed one ran, the destructive one was denied.
fn check_served(events: &[AgentEvent], backend: &str) {
    let asked: Vec<&ApprovalRequest> = events
        .iter()
        .filter_map(|e| match e {
            AgentEvent::ApprovalRequested { request } => Some(request),
            _ => None,
        })
        .collect();
    assert_eq!(asked.len(), 2, "{events:#?}");
    assert_eq!(asked[0].tool, "echo");
    assert_eq!(asked[1].tool, "paint");
    assert!(asked
        .iter()
        .all(|r| r.origin == ToolOrigin::served(backend)));
    let all = text(events);
    assert!(
        all.contains("tools=echo,paint results=echo:hello|User denied: not today!"),
        "{all}"
    );
}

// ------------------------------------------------------------ the tests

async fn an_acp_agent_calls_our_tools_through_our_approver() {
    let dir = tempfile::tempdir().unwrap();
    let other = McpServerSpec::stdio("other", "/bin/true");
    let (events, _) = go(&acp_spec(), dir.path(), Posture::Supervised, vec![other]).await;
    check_served(&events, "fake-acp");
    assert!(text(&events).contains("servers=cosmos,other "));
}

async fn claude_gets_an_mcp_json_that_is_removed_after_the_run() {
    let dir = tempfile::tempdir().unwrap();
    let (events, _) = go(&claude_spec(), dir.path(), Posture::Unattended, vec![]).await;
    check_served(&events, "claude");
    assert!(text(&events).contains("servers=cosmos "));
    assert!(!dir.path().join(CLAUDE_MCP_FILE).exists());
}

async fn a_users_mcp_json_is_merged_and_put_back() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(CLAUDE_MCP_FILE);
    let original = "{\"mcpServers\": {\"mine\": {\"command\": \"mine-mcp\"}}}\n";
    std::fs::write(&path, original).unwrap();
    let (events, _) = go(&claude_spec(), dir.path(), Posture::Unattended, vec![]).await;
    assert!(text(&events).contains("servers=cosmos,mine "));
    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
}

async fn the_bearer_token_never_reaches_an_exported_trace() {
    let dir = tempfile::tempdir().unwrap();
    let (events, token) = go(&acp_spec(), dir.path(), Posture::Supervised, vec![]).await;
    // The agent echoed the token it was given, so the raw stream has it.
    assert!(serde_json::to_string(&events).unwrap().contains(&token));

    let redactor = EventRedactor::new(
        Redactor::builtin().with_secret("mcp_token", &token),
        PayloadPolicy::builtin(),
    );
    let mut trace = TraceBuilder::new("run-1", redactor);
    for e in &events {
        trace.push(e);
    }
    let mut exporter = JsonlExporter::new(Vec::new());
    let batch = trace.take_batch();
    exporter.export(&batch);
    let exported = String::from_utf8(exporter.into_inner()).unwrap();
    assert!(!exported.contains(&token), "{exported}");
    assert!(exported.contains("[REDACTED:mcp_token]"), "{exported}");
}

// ------------------------------------------------------------ the harness

type Test = fn() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()>>>;

macro_rules! tests {
    ($($name:ident),* $(,)?) => {
        &[$((stringify!($name), (|| Box::pin($name())) as Test)),*]
    };
}

fn main() {
    match std::env::var("FAKE_MCP_AGENT").as_deref() {
        Ok("acp") => return acp_agent(),
        Ok("claude") => return claude_agent(),
        _ => {}
    }
    let all: &[(&str, Test)] = tests![
        an_acp_agent_calls_our_tools_through_our_approver,
        claude_gets_an_mcp_json_that_is_removed_after_the_run,
        a_users_mcp_json_is_merged_and_put_back,
        the_bearer_token_never_reaches_an_exported_trace,
    ];
    let filters: Vec<String> = std::env::args()
        .skip(1)
        .filter(|a| !a.starts_with('-'))
        .collect();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    let mut ran = 0;
    for (name, test) in all {
        if !filters.is_empty() && !filters.iter().any(|f| name.contains(f.as_str())) {
            continue;
        }
        rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(30), test())
                .await
                .unwrap_or_else(|_| panic!("{name} timed out"));
        });
        println!("test {name} ... ok");
        ran += 1;
    }
    println!("\ntest result: ok. {ran} passed");
}
