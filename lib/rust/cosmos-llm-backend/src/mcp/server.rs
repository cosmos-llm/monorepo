//! Our tools as an MCP server (feature `mcp`).

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cosmos_llm::CancellationToken;
use cosmos_llm_tool::{
    AgentEvent, ApprovalRequest, ApprovalScope, Approver, Decision, Executor, OutputLimit,
    Registry, ToolContext, ToolDefinition, ToolEffect, ToolOrigin, ToolOutcome, ToolSpec,
};
use serde_json::{json, Value};
use tokio::io::{
    AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader,
};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio::task::{JoinHandle, JoinSet};

use super::bundle::{McpServerSpec, ToolBundle};
use super::relay::{ADDR_ENV, TOKEN_ENV};

/// The MCP protocol version this server prefers. A client asking for one of
/// the other versions it knows (`2024-11-05`, `2025-03-26`) gets that one.
pub const MCP_PROTOCOL_VERSION: &str = "2025-06-18";

const VERSIONS: &[&str] = &["2024-11-05", "2025-03-26", MCP_PROTOCOL_VERSION];

/// The longest line read from a client.
const MAX_LINE: usize = 16 * 1024 * 1024;

/// How long a new connection has to present the token.
const AUTH_TIMEOUT: Duration = Duration::from_secs(10);

const PARSE_ERROR: i64 = -32700;
const INVALID_REQUEST: i64 = -32600;
const METHOD_NOT_FOUND: i64 = -32601;
const INVALID_PARAMS: i64 = -32602;

#[derive(Default)]
struct State {
    next_call: u64,
    grants: Vec<ApprovalScope>,
    aborted: bool,
}

/// Serves tools from a [`Registry`] over MCP, with every call approved by
/// our [`Approver`]. See the [module docs](super).
///
/// Clones share their grants, call counter and abort state, so every
/// connection the agent opens in one run is one approval session.
///
/// # Calls
///
/// A `tools/call` becomes, on the [`events`](Self::events) channel:
/// `ToolCallReady` (origin [`ToolOrigin::Served`]), `ApprovalRequested` and
/// `ApprovalResolved` (skipped when an earlier `AllowAlways` covers it),
/// `ToolStarted` when allowed, and `ToolFinished`. Call ids are `mcp_<n>`.
/// A denial goes back to the agent as an error result with the reason, as
/// our loop tells its own model. An `Abort` denies this call and every
/// later one, and fires the [`cancel_on_abort`](Self::cancel_on_abort)
/// token so the run stops. Approvals are asked one at a time; approved
/// calls run concurrently.
#[derive(Clone)]
pub struct ToolServer {
    registry: Arc<Registry>,
    approver: Arc<dyn Approver>,
    only: Option<Vec<String>>,
    backend: String,
    name: String,
    events: Option<mpsc::Sender<AgentEvent>>,
    abort: Option<CancellationToken>,
    limit: OutputLimit,
    state: Arc<Mutex<State>>,
    asking: Arc<tokio::sync::Mutex<()>>,
}

impl std::fmt::Debug for ToolServer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ToolServer")
            .field("name", &self.name)
            .field("backend", &self.backend)
            .field("tools", &self.tool_names())
            .finish_non_exhaustive()
    }
}

fn lock(m: &Mutex<State>) -> std::sync::MutexGuard<'_, State> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

impl ToolServer {
    /// Serves every tool in `registry`, asking `approver` before each call.
    pub fn new(registry: Arc<Registry>, approver: Arc<dyn Approver>) -> Self {
        Self {
            registry,
            approver,
            only: None,
            backend: String::new(),
            name: "cosmos".to_owned(),
            events: None,
            abort: None,
            limit: OutputLimit::default(),
            state: Arc::default(),
            asking: Arc::default(),
        }
    }

    /// Serves only these tools.
    #[must_use]
    pub fn only<I, S>(mut self, names: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.only = Some(names.into_iter().map(Into::into).collect());
        self
    }

    /// The backend the calls come from, for [`ToolOrigin::Served`].
    #[must_use]
    pub fn backend(mut self, id: impl Into<String>) -> Self {
        self.backend = id.into();
        self
    }

    /// The server's name in the bundle (`cosmos` by default).
    #[must_use]
    pub fn name(mut self, name: impl Into<String>) -> Self {
        self.name = name.into();
        self
    }

    /// Where the call events go.
    #[must_use]
    pub fn events(mut self, tx: mpsc::Sender<AgentEvent>) -> Self {
        self.events = Some(tx);
        self
    }

    /// Fired when the approver answers `Abort`.
    #[must_use]
    pub fn cancel_on_abort(mut self, token: CancellationToken) -> Self {
        self.abort = Some(token);
        self
    }

    /// The limit for a result's text when the tool sets none.
    #[must_use]
    pub fn output_limit(mut self, limit: OutputLimit) -> Self {
        self.limit = limit;
        self
    }

    /// Whether an approver answered `Abort`.
    pub fn aborted(&self) -> bool {
        lock(&self.state).aborted
    }

    fn tool(&self, name: &str) -> Option<&ToolDefinition> {
        if let Some(only) = &self.only {
            if !only.iter().any(|n| n == name) {
                return None;
            }
        }
        self.registry.get(name)
    }

    fn tool_names(&self) -> Vec<String> {
        let mut names: Vec<String> = self
            .registry
            .names()
            .into_iter()
            .filter(|n| self.tool(n).is_some())
            .cloned()
            .collect();
        names.sort();
        names
    }

    /// The served tools' specs, by name.
    pub fn specs(&self) -> Vec<ToolSpec> {
        self.tool_names()
            .iter()
            .filter_map(|n| self.tool(n))
            .map(ToolDefinition::spec)
            .collect()
    }

    /// The `tools/list` entry for one tool, with MCP's annotations: read
    /// only, destructive and idempotent from the spec, and `billable` under
    /// `_meta`.
    pub fn mcp_tool(spec: &ToolSpec) -> Value {
        let read_only = spec.static_effect() == ToolEffect::ReadOnly;
        let mut tool = json!({
            "name": spec.name,
            "description": spec.description,
            "inputSchema": spec.to_anthropic_schema()["input_schema"],
            "annotations": {
                "readOnlyHint": read_only,
                "destructiveHint": spec.hints.destructive,
                "idempotentHint": spec.idempotent,
            },
        });
        if spec.billable {
            tool["_meta"] = json!({"cosmos/billable": true});
        }
        tool
    }

    /// Serves one MCP session on `reader`/`writer` until the client closes
    /// its end. Calls still running then are finished first.
    ///
    /// # Errors
    ///
    /// Reading fails, or a line is longer than 16 MiB.
    pub async fn serve<R, W>(&self, reader: R, writer: W) -> std::io::Result<()>
    where
        R: AsyncRead + Unpin,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        self.serve_buffered(BufReader::new(reader), writer).await
    }

    async fn serve_buffered<R, W>(&self, mut reader: R, writer: W) -> std::io::Result<()>
    where
        R: AsyncBufRead + Unpin,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
        let write_task = tokio::spawn(async move {
            let mut writer = writer;
            while let Some(v) = rx.recv().await {
                let mut line = v.to_string();
                line.push('\n');
                if writer.write_all(line.as_bytes()).await.is_err() || writer.flush().await.is_err()
                {
                    break;
                }
            }
            let _ = writer.shutdown().await;
        });
        let mut calls = JoinSet::new();
        let result = loop {
            let line = match read_line(&mut reader).await {
                Ok(Some(l)) => l,
                Ok(None) => break Ok(()),
                Err(e) => break Err(e),
            };
            if line.trim().is_empty() {
                continue;
            }
            let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                let _ = tx.send(error(&Value::Null, PARSE_ERROR, "parse error"));
                continue;
            };
            let id = msg.get("id").cloned();
            let method = msg.get("method").and_then(Value::as_str).map(str::to_owned);
            match (id, method) {
                // A notification (`notifications/initialized`, a cancel):
                // nothing to answer.
                (None, Some(_)) => {}
                (Some(id), Some(method)) => {
                    let params = msg.get("params").cloned().unwrap_or(Value::Null);
                    if method == "tools/call" {
                        let server = self.clone();
                        let tx = tx.clone();
                        calls.spawn(async move {
                            let _ = tx.send(server.call(&id, &params).await);
                        });
                    } else {
                        let _ = tx.send(self.answer(&id, &method, &params));
                    }
                }
                // A response to a request we never send, or junk.
                (Some(id), None) if msg.get("result").is_none() && msg.get("error").is_none() => {
                    let _ = tx.send(error(&id, INVALID_REQUEST, "no method"));
                }
                _ => {}
            }
        };
        while calls.join_next().await.is_some() {}
        drop(tx);
        let _ = write_task.await;
        result
    }

    fn answer(&self, id: &Value, method: &str, params: &Value) -> Value {
        match method {
            "initialize" => {
                let asked = params.get("protocolVersion").and_then(Value::as_str);
                let version = asked
                    .filter(|v| VERSIONS.contains(v))
                    .unwrap_or(MCP_PROTOCOL_VERSION);
                ok(
                    id,
                    json!({
                        "protocolVersion": version,
                        "capabilities": {"tools": {"listChanged": false}},
                        "serverInfo": {"name": self.name, "version": env!("CARGO_PKG_VERSION")},
                    }),
                )
            }
            "ping" => ok(id, json!({})),
            "tools/list" => {
                let tools: Vec<Value> = self.specs().iter().map(Self::mcp_tool).collect();
                ok(id, json!({ "tools": tools }))
            }
            other => error(id, METHOD_NOT_FOUND, &format!("method not found: {other}")),
        }
    }

    async fn emit(&self, event: AgentEvent) {
        if let Some(tx) = &self.events {
            let _ = tx.send(event).await;
        }
    }

    async fn call(&self, id: &Value, params: &Value) -> Value {
        let Some(name) = params.get("name").and_then(Value::as_str) else {
            return error(id, INVALID_PARAMS, "tools/call needs a name");
        };
        let Some(tool) = self.tool(name) else {
            return error(id, INVALID_PARAMS, &format!("unknown tool: {name}"));
        };
        let input = match params.get("arguments") {
            None | Some(Value::Null) => json!({}),
            Some(v) => v.clone(),
        };
        let outcome = self.run(tool, input).await;
        let text = outcome.as_text();
        ok(
            id,
            json!({"content": [{"type": "text", "text": text}], "isError": outcome.is_error}),
        )
    }

    /// Approves and runs one call, sending its events.
    async fn run(&self, tool: &ToolDefinition, input: Value) -> ToolOutcome {
        let call_id = {
            let mut st = lock(&self.state);
            st.next_call += 1;
            format!("mcp_{}", st.next_call)
        };
        let origin = ToolOrigin::served(self.backend.clone());
        self.emit(AgentEvent::ToolCallReady {
            call_id: call_id.clone(),
            name: tool.name.clone(),
            input: input.clone(),
            origin: origin.clone(),
        })
        .await;

        let denied = self.approve(tool, &call_id, &input, origin).await;
        let outcome = match denied {
            Some(outcome) => outcome,
            None => {
                self.emit(AgentEvent::ToolStarted {
                    call_id: call_id.clone(),
                })
                .await;
                let ctx = ToolContext::detached(call_id.clone());
                match Executor::execute_with(tool, input, ctx).await {
                    Ok(value) => {
                        let limited = Executor::limit_result(tool, &value, &self.limit, None);
                        let mut outcome = ToolOutcome::text(limited.text);
                        outcome.truncated = limited.truncated;
                        outcome
                    }
                    Err(err) => ToolOutcome::error(format!("Tool error: {err}")),
                }
            }
        };
        self.emit(AgentEvent::ToolFinished {
            call_id,
            result: outcome.clone(),
        })
        .await;
        outcome
    }

    /// `None` when the call may run; otherwise the result to send back.
    async fn approve(
        &self,
        tool: &ToolDefinition,
        call_id: &str,
        input: &Value,
        origin: ToolOrigin,
    ) -> Option<ToolOutcome> {
        // One question at a time, as in our own loop.
        let _turn = self.asking.lock().await;
        let hints = tool.call_hints(input);
        {
            let st = lock(&self.state);
            if st.aborted {
                return Some(ToolOutcome::error(
                    "The run was aborted; this call was not made.",
                ));
            }
            if st
                .grants
                .iter()
                .any(|g| g.covers(&tool.name, input, &hints))
            {
                return None;
            }
        }
        let mut req =
            ApprovalRequest::new(call_id, tool.name.clone(), input.clone()).with_origin(origin);
        req.hints = hints;
        req.preview = tool.call_preview(input);
        self.emit(AgentEvent::ApprovalRequested {
            request: req.clone(),
        })
        .await;
        let decision = self.approver.check(&req).await;
        self.emit(AgentEvent::ApprovalResolved {
            call_id: call_id.to_owned(),
            decision: decision.clone(),
        })
        .await;
        match decision {
            Decision::Allow => None,
            Decision::AllowAlways { scope } => {
                lock(&self.state).grants.push(scope);
                None
            }
            Decision::Deny { reason } => Some(ToolOutcome::error(match reason {
                Some(r) => format!("User denied: {r}"),
                None => "User denied this tool call.".to_owned(),
            })),
            // `Abort`, and anything added later: refuse.
            _ => {
                lock(&self.state).aborted = true;
                if let Some(t) = &self.abort {
                    t.cancel();
                }
                Some(ToolOutcome::error("User aborted the run."))
            }
        }
    }

    /// Listens on a loopback port for relays (see the
    /// [module docs](super)), with a new random token. Each connection must
    /// send the token as its first line within ten seconds; then it is one
    /// MCP session. Stops when the handle is shut down or dropped.
    ///
    /// # Errors
    ///
    /// Binding the socket, or drawing the token, fails.
    pub async fn listen(&self) -> std::io::Result<ServerHandle> {
        let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
        let addr = listener.local_addr()?;
        let token = new_token()?;
        let server = self.clone();
        let expected = token.clone();
        let task = tokio::spawn(async move {
            let mut sessions = JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let Ok((stream, _)) = accepted else { continue };
                        let server = server.clone();
                        let expected = expected.clone();
                        sessions.spawn(async move {
                            let (read, write) = stream.into_split();
                            let mut reader = BufReader::new(read);
                            let auth = tokio::time::timeout(AUTH_TIMEOUT, read_short_line(&mut reader)).await;
                            match auth {
                                Ok(Some(line)) if same(line.trim().as_bytes(), expected.as_bytes()) => {
                                    let _ = server.serve_buffered(reader, write).await;
                                }
                                _ => {}
                            }
                        });
                    }
                    Some(_) = sessions.join_next(), if !sessions.is_empty() => {}
                }
            }
        });
        Ok(ServerHandle {
            addr,
            token,
            name: self.name.clone(),
            specs: self.specs(),
            task,
        })
    }
}

/// A [`ToolServer`] listening for relays. Dropping it stops the listener
/// and every session.
#[derive(Debug)]
pub struct ServerHandle {
    addr: SocketAddr,
    token: String,
    name: String,
    specs: Vec<ToolSpec>,
    task: JoinHandle<()>,
}

impl ServerHandle {
    /// The loopback address.
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// The per-run bearer token. Register it with the trace redactor.
    pub fn token(&self) -> &str {
        &self.token
    }

    /// The bundle entry: `program args` run as a stdio MCP server with the
    /// address and token in its environment ([`ADDR_ENV`], [`TOKEN_ENV`]).
    /// `program` is the `cosmos-llm-mcp-relay` binary, or the host's own
    /// executable with a subcommand that calls
    /// [`relay_from_env`](super::relay_from_env).
    pub fn entry<I, S>(&self, program: impl Into<PathBuf>, args: I) -> McpServerSpec
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let mut spec = McpServerSpec::stdio(
            self.name.clone(),
            program.into().to_string_lossy().into_owned(),
        )
        .env(ADDR_ENV, self.addr.to_string())
        .env(TOKEN_ENV, self.token.clone())
        .host(true);
        for a in args {
            spec = spec.arg(a);
        }
        spec
    }

    /// A bundle with just this server and the tools it serves.
    pub fn bundle<I, S>(&self, program: impl Into<PathBuf>, args: I) -> ToolBundle
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        ToolBundle::new()
            .server(self.entry(program, args))
            .local_tools(self.specs.clone())
    }

    /// Stops listening and ends every session.
    pub fn shutdown(self) {}
}

impl Drop for ServerHandle {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn ok(id: &Value, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

fn error(id: &Value, code: i64, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

/// One line without its newline; `None` at EOF.
async fn read_line<R: AsyncBufRead + Unpin>(reader: &mut R) -> std::io::Result<Option<String>> {
    let mut line = Vec::new();
    loop {
        let buf = reader.fill_buf().await?;
        if buf.is_empty() {
            return Ok((!line.is_empty()).then(|| String::from_utf8_lossy(&line).into_owned()));
        }
        let (take, done) = match buf.iter().position(|b| *b == b'\n') {
            Some(i) => (i + 1, true),
            None => (buf.len(), false),
        };
        line.extend_from_slice(&buf[..take]);
        reader.consume(take);
        if line.len() > MAX_LINE {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "MCP line too long",
            ));
        }
        if done {
            line.pop();
            return Ok(Some(String::from_utf8_lossy(&line).into_owned()));
        }
    }
}

/// The token line: at most 1 KiB.
async fn read_short_line<R: AsyncBufRead + Unpin>(reader: &mut R) -> Option<String> {
    let mut line = String::new();
    let mut limited = reader.take(1024);
    limited.read_line(&mut line).await.ok()?;
    line.ends_with('\n').then_some(line)
}

/// Constant-time comparison.
fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn new_token() -> std::io::Result<String> {
    let mut bytes = [0u8; 32];
    getrandom::getrandom(&mut bytes).map_err(|e| std::io::Error::other(e.to_string()))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use cosmos_llm_tool::{AllowAll, FnApprover, ParameterType};

    fn registry() -> Arc<Registry> {
        let mut r = Registry::new();
        r.register(
            ToolDefinition::new("echo")
                .description("Echoes")
                .param("text", ParameterType::String, true, "what")
                .read_only(true)
                .idempotent(true)
                .handler(|p| Ok(p["text"].clone())),
        );
        r.register(
            ToolDefinition::new("paint")
                .destructive(true)
                .billable(true)
                .handler(|_| Ok(json!("painted"))),
        );
        Arc::new(r)
    }

    /// A scripted MCP client: sends `requests`, returns every response.
    async fn session(server: &ToolServer, requests: &[Value]) -> Vec<Value> {
        let (client, server_end) = tokio::io::duplex(64 * 1024);
        let (sr, sw) = tokio::io::split(server_end);
        let s = server.clone();
        let task = tokio::spawn(async move { s.serve(sr, sw).await });
        let (cr, mut cw) = tokio::io::split(client);
        for r in requests {
            cw.write_all(format!("{r}\n").as_bytes()).await.unwrap();
        }
        cw.shutdown().await.unwrap();
        let mut lines = BufReader::new(cr).lines();
        let mut out = Vec::new();
        while let Some(l) = lines.next_line().await.unwrap() {
            out.push(serde_json::from_str(&l).unwrap());
        }
        task.await.unwrap().unwrap();
        out
    }

    fn req(id: u64, method: &str, params: Value) -> Value {
        json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
    }

    #[tokio::test]
    async fn lists_and_calls_local_tools() {
        let server = ToolServer::new(registry(), Arc::new(AllowAll));
        let out = session(
            &server,
            &[
                req(1, "initialize", json!({"protocolVersion": "2025-03-26"})),
                json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                req(2, "tools/list", json!({})),
                req(
                    3,
                    "tools/call",
                    json!({"name": "echo", "arguments": {"text": "hi"}}),
                ),
                req(4, "tools/call", json!({"name": "nope"})),
                req(5, "resources/list", json!({})),
            ],
        )
        .await;
        let by_id = |id: u64| out.iter().find(|m| m["id"] == id).unwrap().clone();
        assert_eq!(by_id(1)["result"]["protocolVersion"], "2025-03-26");
        let tools = by_id(2)["result"]["tools"].clone();
        assert_eq!(tools[0]["name"], "echo");
        assert_eq!(tools[0]["inputSchema"]["required"], json!(["text"]));
        assert_eq!(
            tools[0]["annotations"],
            json!({"readOnlyHint": true, "destructiveHint": false, "idempotentHint": true})
        );
        assert_eq!(tools[1]["_meta"]["cosmos/billable"], true);
        assert_eq!(
            by_id(3)["result"],
            json!({"content": [{"type": "text", "text": "hi"}], "isError": false})
        );
        assert_eq!(by_id(4)["error"]["code"], INVALID_PARAMS);
        assert_eq!(by_id(5)["error"]["code"], METHOD_NOT_FOUND);
        assert_eq!(out.len(), 5);
    }

    #[tokio::test]
    async fn calls_go_through_the_approver_and_send_events() {
        let approver = FnApprover::new(|r: &ApprovalRequest| {
            if r.hints.destructive {
                Decision::deny("no painting")
            } else {
                Decision::AllowAlways {
                    scope: ApprovalScope::Tool {
                        name: r.tool.clone(),
                    },
                }
            }
        });
        let (tx, mut rx) = mpsc::channel(64);
        let server = ToolServer::new(registry(), Arc::new(approver))
            .backend("claude")
            .events(tx);
        let out = session(
            &server,
            &[
                req(1, "tools/call", json!({"name": "paint", "arguments": {}})),
                req(
                    2,
                    "tools/call",
                    json!({"name": "echo", "arguments": {"text": "a"}}),
                ),
                req(
                    3,
                    "tools/call",
                    json!({"name": "echo", "arguments": {"text": "b"}}),
                ),
            ],
        )
        .await;
        let paint = out.iter().find(|m| m["id"] == 1).unwrap();
        assert_eq!(paint["result"]["isError"], true);
        assert_eq!(
            paint["result"]["content"][0]["text"],
            "User denied: no painting"
        );
        drop(server);
        let mut events = Vec::new();
        while let Some(e) = rx.recv().await {
            events.push(e);
        }
        let asked: Vec<&ApprovalRequest> = events
            .iter()
            .filter_map(|e| match e {
                AgentEvent::ApprovalRequested { request } => Some(request),
                _ => None,
            })
            .collect();
        // The second echo is covered by the first one's grant.
        assert_eq!(asked.len(), 2, "{events:#?}");
        assert!(asked
            .iter()
            .all(|r| r.origin == ToolOrigin::served("claude")));
        let started = events
            .iter()
            .filter(|e| matches!(e, AgentEvent::ToolStarted { .. }))
            .count();
        assert_eq!(started, 2);
        let finished = events
            .iter()
            .filter(|e| matches!(e, AgentEvent::ToolFinished { .. }))
            .count();
        assert_eq!(finished, 3);
    }

    #[tokio::test]
    async fn abort_refuses_the_rest_and_fires_the_token() {
        let token = CancellationToken::new();
        let server = ToolServer::new(
            registry(),
            Arc::new(FnApprover::new(|_: &ApprovalRequest| Decision::Abort)),
        )
        .cancel_on_abort(token.clone());
        let out = session(
            &server,
            &[req(
                1,
                "tools/call",
                json!({"name": "echo", "arguments": {"text": "a"}}),
            )],
        )
        .await;
        assert_eq!(out[0]["result"]["isError"], true);
        assert!(token.is_cancelled() && server.aborted());
    }

    #[tokio::test]
    async fn only_listed_tools_are_served() {
        let server = ToolServer::new(registry(), Arc::new(AllowAll)).only(["echo"]);
        assert_eq!(server.specs().len(), 1);
        let out = session(&server, &[req(1, "tools/call", json!({"name": "paint"}))]).await;
        assert_eq!(out[0]["error"]["code"], INVALID_PARAMS);
    }

    #[tokio::test]
    async fn the_listener_wants_the_token_first() {
        use tokio::net::TcpStream;
        let server = ToolServer::new(registry(), Arc::new(AllowAll));
        let handle = server.listen().await.unwrap();
        assert_eq!(handle.token().len(), 64);

        let mut bad = TcpStream::connect(handle.addr()).await.unwrap();
        bad.write_all(b"wrong\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n")
            .await
            .unwrap();
        let mut got = String::new();
        let n = BufReader::new(&mut bad)
            .read_line(&mut got)
            .await
            .unwrap_or(0);
        assert_eq!(n, 0, "no answer without the token: {got}");

        let mut good = TcpStream::connect(handle.addr()).await.unwrap();
        good.write_all(format!("{}\n{}\n", handle.token(), req(1, "ping", json!({}))).as_bytes())
            .await
            .unwrap();
        let mut line = String::new();
        BufReader::new(&mut good)
            .read_line(&mut line)
            .await
            .unwrap();
        let v: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["result"], json!({}));

        let entry = handle.entry("/bin/relay", ["mcp-relay"]);
        assert!(entry.host);
        let b = handle.bundle("/bin/relay", Vec::<String>::new());
        assert_eq!(b.local_tools.len(), 2);
        assert!(b.checked().is_ok());
    }
}
