//! Being driven (../TODO/-1133): the core behind ACP and open-design's JSONL
//! profile, with a scripted peer on the other end of an in-memory pipe.

mod common;

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use common::*;
use cosmos_llm::providers::mock::MockProvider;
use cosmos_llm_agent_core::host::acp::{serve_acp, AcpHostOptions};
use cosmos_llm_agent_core::host::profile::{
    serve_profile, ProfileCommand, ProfileFrame, ProfileLine, ProfileOptions, ResultStatus,
};
use cosmos_llm_agent_core::{ApprovalMode, Core, CoreError, CoreFactory, HostRequest};
use cosmos_llm_coding_tools::{CodingTools, DiskFs};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, ReadHalf, WriteHalf};
use tokio::task::JoinHandle;

/// Mocks handed out one per core started.
struct Factory {
    mocks: Mutex<Vec<MockProvider>>,
    sessions: std::path::PathBuf,
    mode: ApprovalMode,
    ask_user: bool,
    seen: Mutex<Vec<HostRequest>>,
}

impl Factory {
    fn new(mocks: Vec<MockProvider>, sessions: &Path, mode: ApprovalMode) -> Self {
        Self {
            mocks: Mutex::new(mocks),
            sessions: sessions.to_owned(),
            mode,
            ask_user: false,
            seen: Mutex::new(Vec::new()),
        }
    }

    fn ask_user(mut self) -> Self {
        self.ask_user = true;
        self
    }
}

impl CoreFactory for Factory {
    fn start(
        &self,
        req: &HostRequest,
    ) -> cosmos_llm_agent_core::Result<(
        cosmos_llm_agent_core::CoreHandle,
        tokio::sync::mpsc::Receiver<cosmos_llm_agent_core::Event>,
    )> {
        self.seen.lock().unwrap().push(req.clone());
        let mock = {
            let mut m = self.mocks.lock().unwrap();
            if m.is_empty() {
                return Err(CoreError::Setup("no more mocks".into()));
            }
            m.remove(0)
        };
        let mut cfg = config(&req.cwd, &self.sessions);
        cfg.permissions.mode = self.mode;
        let mut reg = registry();
        let tools = CodingTools::new(Arc::new(DiskFs::new(&req.cwd).unwrap()));
        tools.register_all(&mut reg);
        let mut b = Core::builder(cfg)
            .completer(completer(mock))
            .tools(reg)
            .ask_user(self.ask_user);
        if let Some(id) = &req.resume {
            b = b.resume(cosmos_llm_agent_core::ResumeFrom::Id(id.clone()));
        }
        b.start()
    }
}

/// The host's end of the pipe.
struct Peer {
    lines: tokio::io::Lines<BufReader<ReadHalf<DuplexStream>>>,
    w: WriteHalf<DuplexStream>,
    next_id: u64,
    /// Notifications seen while waiting for responses.
    seen: Vec<Value>,
}

impl Peer {
    async fn send(&mut self, v: Value) {
        let mut line = v.to_string();
        line.push('\n');
        self.w.write_all(line.as_bytes()).await.unwrap();
    }

    async fn line(&mut self) -> Value {
        let l = tokio::time::timeout(Duration::from_secs(10), self.lines.next_line())
            .await
            .expect("timed out waiting for the agent")
            .unwrap()
            .expect("the agent closed its output");
        serde_json::from_str(&l).unwrap()
    }

    /// Sends a request; returns its response. Server requests in between
    /// are answered by `answer`.
    async fn call_with(
        &mut self,
        method: &str,
        params: Value,
        mut answer: impl FnMut(&Value) -> Value,
    ) -> Value {
        self.next_id += 1;
        let id = self.next_id;
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
            .await;
        loop {
            let m = self.line().await;
            if m.get("method").is_some() && m.get("id").is_some() {
                let result = answer(&m);
                self.seen.push(m.clone());
                self.send(json!({"jsonrpc": "2.0", "id": m["id"], "result": result}))
                    .await;
            } else if m.get("method").is_some() {
                self.seen.push(m);
            } else if m["id"] == json!(id) {
                return m;
            }
        }
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        self.call_with(method, params, |m| panic!("unexpected request {m}"))
            .await
    }

    fn updates(&self, kind: &str) -> Vec<&Value> {
        self.seen
            .iter()
            .filter(|m| m["method"] == "session/update")
            .map(|m| &m["params"]["update"])
            .filter(|u| u["sessionUpdate"] == kind)
            .collect()
    }

    fn text(&self) -> String {
        self.updates("agent_message_chunk")
            .iter()
            .filter_map(|u| u["content"]["text"].as_str())
            .collect()
    }
}

fn acp(factory: Factory) -> (Peer, JoinHandle<()>, Arc<Factory>) {
    let (peer, agent) = tokio::io::duplex(1 << 16);
    let (ar, aw) = tokio::io::split(agent);
    let (pr, pw) = tokio::io::split(peer);
    let factory = Arc::new(factory);
    let f = factory.clone();
    let task = tokio::spawn(async move {
        serve_acp(f.as_ref(), ar, aw, &AcpHostOptions::default())
            .await
            .unwrap();
    });
    (
        Peer {
            lines: BufReader::new(pr).lines(),
            w: pw,
            next_id: 0,
            seen: Vec::new(),
        },
        task,
        factory,
    )
}

async fn new_session(p: &mut Peer, cwd: &Path) -> String {
    let init = p
        .call(
            "initialize",
            json!({"protocolVersion": 1, "clientCapabilities": {}}),
        )
        .await;
    assert_eq!(init["result"]["agentCapabilities"]["loadSession"], true);
    let r = p
        .call("session/new", json!({"cwd": cwd, "mcpServers": []}))
        .await;
    assert_eq!(
        r["result"]["modes"]["availableModes"]
            .as_array()
            .unwrap()
            .len(),
        4
    );
    r["result"]["sessionId"].as_str().unwrap().to_owned()
}

fn prompt(sid: &str, text: &str) -> Value {
    json!({"sessionId": sid, "prompt": [{"type": "text", "text": text}]})
}

// ---------------------------------------------------------------- ACP

#[tokio::test]
async fn an_acp_prompt_streams_updates_and_ends_the_turn() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call("peek", json!({}))
        .respond("hello");
    let (mut p, task, _) = acp(Factory::new(vec![mock], sess.path(), ApprovalMode::Ask));
    let sid = new_session(&mut p, cwd.path()).await;
    let r = p.call("session/prompt", prompt(&sid, "look")).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "{r}");
    assert!(r["result"]["usage"].is_object());
    assert_eq!(p.text(), "hello");
    let calls = p.updates("tool_call");
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0]["title"], "peek");
    let done: Vec<_> = p
        .updates("tool_call_update")
        .into_iter()
        .filter(|u| u["status"] == "completed")
        .collect();
    assert_eq!(done[0]["content"][0]["content"]["text"], "peeked");
    // Unknown methods are refused.
    let r = p.call("fs/whatever", json!({})).await;
    assert_eq!(r["error"]["code"], -32601);
    drop(p);
    task.await.unwrap();
}

#[tokio::test]
async fn an_approval_goes_to_the_editor() {
    for (option, written) in [("allow_once", true), ("reject_once", false)] {
        let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mock = MockProvider::new()
            .respond_with_tool_call("write", json!({"file_path": "a.txt", "content": "hi\n"}))
            .respond("done");
        let (mut p, _task, _) = acp(Factory::new(vec![mock], sess.path(), ApprovalMode::Ask));
        let sid = new_session(&mut p, cwd.path()).await;
        let r = p
            .call_with("session/prompt", prompt(&sid, "write it"), |m| {
                assert_eq!(m["method"], "session/request_permission");
                assert_eq!(m["params"]["toolCall"]["kind"], "edit");
                assert_eq!(m["params"]["toolCall"]["locations"][0]["path"], "a.txt");
                let ids: Vec<&str> = m["params"]["options"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|o| o["optionId"].as_str().unwrap())
                    .collect();
                assert_eq!(ids, ["allow_once", "allow_always", "reject_once"]);
                json!({"outcome": {"outcome": "selected", "optionId": option}})
            })
            .await;
        assert_eq!(r["result"]["stopReason"], "end_turn");
        assert_eq!(cwd.path().join("a.txt").exists(), written, "{option}");
    }
}

#[tokio::test]
async fn an_ask_user_choice_is_a_permission_request() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call(
            "ask_user",
            json!({"prompt": "Which palette?", "options": ["dusk", "neon"]}),
        )
        .respond("neon it is");
    let factory = Factory::new(vec![mock], sess.path(), ApprovalMode::Ask).ask_user();
    let (mut p, _task, _) = acp(factory);
    let sid = new_session(&mut p, cwd.path()).await;
    let r = p
        .call_with("session/prompt", prompt(&sid, "pick"), |m| {
            assert_eq!(m["params"]["toolCall"]["title"], "Which palette?");
            let names: Vec<&str> = m["params"]["options"]
                .as_array()
                .unwrap()
                .iter()
                .map(|o| o["name"].as_str().unwrap())
                .collect();
            assert_eq!(names, ["dusk", "neon", "Decline"]);
            json!({"outcome": {"outcome": "selected", "optionId": "option_1"}})
        })
        .await;
    assert_eq!(r["result"]["stopReason"], "end_turn");
    let finished = p
        .updates("tool_call_update")
        .into_iter()
        .find(|u| u["status"] == "completed")
        .cloned()
        .unwrap();
    assert!(
        finished["content"][0]["content"]["text"]
            .as_str()
            .unwrap()
            .contains("neon"),
        "{finished}"
    );
}

#[tokio::test]
async fn cancelling_ends_the_prompt_cancelled() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call("slow", json!({}))
        .respond("never");
    let (mut p, _task, _) = acp(Factory::new(
        vec![mock],
        sess.path(),
        ApprovalMode::FullAuto,
    ));
    let sid = new_session(&mut p, cwd.path()).await;
    p.next_id += 1;
    let id = p.next_id;
    p.send(json!({"jsonrpc": "2.0", "id": id, "method": "session/prompt", "params": prompt(&sid, "wait")}))
        .await;
    loop {
        let m = p.line().await;
        if m["params"]["update"]["status"] == "in_progress" {
            break;
        }
    }
    p.send(json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": sid}}))
        .await;
    loop {
        let m = p.line().await;
        if m["id"] == json!(id) {
            assert_eq!(m["result"]["stopReason"], "cancelled", "{m}");
            break;
        }
    }
}

#[tokio::test]
async fn a_session_is_loaded_with_its_history_or_refused() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mocks = vec![
        MockProvider::new().respond("first answer"),
        MockProvider::new().respond("second answer"),
        MockProvider::new(),
    ];
    let (mut p, _task, factory) = acp(Factory::new(mocks, sess.path(), ApprovalMode::Ask));
    let sid = new_session(&mut p, cwd.path()).await;
    p.call("session/prompt", prompt(&sid, "remember this"))
        .await;

    p.seen.clear();
    let r = p
        .call(
            "session/load",
            json!({"sessionId": sid, "cwd": cwd.path(), "mcpServers": []}),
        )
        .await;
    assert!(r.get("error").is_none(), "{r}");
    assert_eq!(
        p.updates("user_message_chunk")[0]["content"]["text"],
        "remember this"
    );
    assert_eq!(p.text(), "first answer");
    assert_eq!(
        factory.seen.lock().unwrap()[1].resume.as_deref(),
        Some(sid.as_str())
    );
    let r = p.call("session/prompt", prompt(&sid, "and now")).await;
    assert_eq!(r["result"]["stopReason"], "end_turn");

    let r = p
        .call(
            "session/load",
            json!({"sessionId": "nope", "cwd": cwd.path(), "mcpServers": []}),
        )
        .await;
    assert!(r["error"]["message"].is_string(), "{r}");
}

#[tokio::test]
async fn modes_and_models_are_ops() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let (mut p, _task, _) = acp(Factory::new(
        vec![MockProvider::new()],
        sess.path(),
        ApprovalMode::Ask,
    ));
    let sid = new_session(&mut p, cwd.path()).await;
    let r = p
        .call(
            "session/set_mode",
            json!({"sessionId": sid, "modeId": "auto_edit"}),
        )
        .await;
    assert_eq!(r["result"], json!({}));
    let r = p
        .call(
            "session/set_mode",
            json!({"sessionId": sid, "modeId": "yolo"}),
        )
        .await;
    assert_eq!(r["error"]["code"], -32602);
    let r = p
        .call(
            "session/set_model",
            json!({"sessionId": sid, "modelId": "mock-2"}),
        )
        .await;
    assert_eq!(r["result"], json!({}));
}

// ---------------------------------------------------------------- profile

struct Host {
    lines: tokio::io::Lines<BufReader<ReadHalf<DuplexStream>>>,
    w: WriteHalf<DuplexStream>,
}

impl Host {
    async fn send(&mut self, cmd: ProfileCommand) {
        let mut line = serde_json::to_string(&ProfileLine::new(cmd)).unwrap();
        line.push('\n');
        self.w.write_all(line.as_bytes()).await.unwrap();
    }

    async fn raw(&mut self, line: &str) {
        self.w.write_all(line.as_bytes()).await.unwrap();
        self.w.write_all(b"\n").await.unwrap();
    }

    async fn frame(&mut self) -> Option<ProfileFrame> {
        let l = tokio::time::timeout(Duration::from_secs(10), self.lines.next_line())
            .await
            .expect("timed out waiting for the agent")
            .unwrap()?;
        let line: ProfileLine<ProfileFrame> = serde_json::from_str(&l).unwrap();
        assert_eq!(line.v, 1);
        Some(line.body)
    }

    /// Frames until the stream ends.
    async fn rest(&mut self) -> Vec<ProfileFrame> {
        let mut out = Vec::new();
        while let Some(f) = self.frame().await {
            out.push(f);
        }
        out
    }
}

fn profile(factory: Factory) -> (Host, JoinHandle<()>) {
    let (peer, agent) = tokio::io::duplex(1 << 16);
    let (ar, aw) = tokio::io::split(agent);
    let (pr, pw) = tokio::io::split(peer);
    let task = tokio::spawn(async move {
        let mut opts = ProfileOptions::default();
        opts.default_provider = "mock".into();
        serve_profile(&factory, ar, aw, &opts).await.unwrap();
    });
    (
        Host {
            lines: BufReader::new(pr).lines(),
            w: pw,
        },
        task,
    )
}

fn execute(id: &str, cwd: &Path) -> ProfileCommand {
    serde_json::from_value(json!({
        "type": "execute", "request_id": id, "cwd": cwd, "prompt": "go", "mcp_servers": []
    }))
    .unwrap()
}

#[tokio::test]
async fn the_profile_answers_probe_then_streams_a_turn_ending_in_result() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call("peek", json!({}))
        .respond("all done");
    let (mut h, task) = profile(Factory::new(vec![mock], sess.path(), ApprovalMode::Ask));
    assert!(matches!(h.frame().await, Some(ProfileFrame::Ready { .. })));
    h.send(ProfileCommand::Probe).await;
    match h.frame().await.unwrap() {
        ProfileFrame::Probe {
            runtime,
            capabilities,
            protocol_version,
            ..
        } => {
            assert_eq!(runtime, "open-design");
            assert_eq!(protocol_version, 1);
            assert!(capabilities.session_resume && capabilities.session_cancel);
        }
        other => panic!("{other:?}"),
    }
    h.raw("{\"v\":1,\"type\":\"launch\"}").await;
    assert!(matches!(
        h.frame().await,
        Some(ProfileFrame::ProtocolError { code, .. }) if code == "DSH_PROFILE_INVALID_COMMAND"
    ));
    h.send(execute("r1", cwd.path())).await;
    let frames = h.rest().await;
    let session = frames
        .iter()
        .find_map(|f| match f {
            ProfileFrame::Session {
                session_id,
                resumed,
                ..
            } => Some((session_id.clone(), *resumed)),
            _ => None,
        })
        .unwrap();
    assert!(!session.1);
    assert!(frames.iter().any(|f| matches!(f, ProfileFrame::ToolCall { name, arguments, .. } if name == "peek" && arguments == "{}")));
    assert!(frames.iter().any(
        |f| matches!(f, ProfileFrame::ToolResult { name, is_error: false, .. } if name == "peek")
    ));
    assert!(frames
        .iter()
        .any(|f| matches!(f, ProfileFrame::Usage { provider, .. } if provider == "mock")));
    match frames.last().unwrap() {
        ProfileFrame::Result {
            request_id,
            status,
            session_id,
            output,
            stop_reason,
            ..
        } => {
            assert_eq!(request_id, "r1");
            assert_eq!(*status, ResultStatus::Completed);
            assert_eq!(*session_id, session.0);
            assert_eq!(output.as_deref(), Some("all done"));
            assert_eq!(stop_reason.as_deref(), Some("finished"));
        }
        other => panic!("{other:?}"),
    }
    task.await.unwrap();
}

#[tokio::test]
async fn cancel_mid_turn_gives_a_cancelled_result() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let mock = MockProvider::new()
        .respond_with_tool_call("slow", json!({}))
        .respond("never");
    let (mut h, task) = profile(Factory::new(
        vec![mock],
        sess.path(),
        ApprovalMode::FullAuto,
    ));
    h.frame().await;
    h.send(execute("r1", cwd.path())).await;
    loop {
        if let Some(ProfileFrame::ToolCall { .. }) = h.frame().await {
            break;
        }
    }
    // One run per process.
    h.send(execute("r2", cwd.path())).await;
    assert!(matches!(
        h.frame().await,
        Some(ProfileFrame::ProtocolError { code, request_id: Some(r), .. }) if code == "DSH_PROFILE_BUSY" && r == "r2"
    ));
    h.send(ProfileCommand::Cancel {
        request_id: "r1".into(),
    })
    .await;
    let frames = h.rest().await;
    assert!(
        matches!(
            frames.last(),
            Some(ProfileFrame::Result {
                status: ResultStatus::Cancelled,
                ..
            })
        ),
        "{frames:?}"
    );
    task.await.unwrap();
}

#[tokio::test]
async fn a_cancel_before_execute_is_kept() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let factory = Factory::new(vec![MockProvider::new()], sess.path(), ApprovalMode::Ask);
    let (mut h, task) = profile(factory);
    h.frame().await;
    h.send(ProfileCommand::Cancel {
        request_id: "r1".into(),
    })
    .await;
    h.send(execute("r1", cwd.path())).await;
    let frames = h.rest().await;
    assert!(
        matches!(
            frames.as_slice(),
            [ProfileFrame::Result {
                status: ResultStatus::Cancelled,
                ..
            }]
        ),
        "{frames:?}"
    );
    task.await.unwrap();
}

#[tokio::test]
async fn an_unknown_resume_is_rejected() {
    let (cwd, sess) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let factory = Factory::new(vec![MockProvider::new()], sess.path(), ApprovalMode::Ask);
    let (mut h, task) = profile(factory);
    h.frame().await;
    let cmd: ProfileCommand = serde_json::from_value(json!({
        "type": "execute", "request_id": "r1", "cwd": cwd.path(), "prompt": "go",
        "resume_session_id": "missing", "mcp_servers": []
    }))
    .unwrap();
    h.send(cmd).await;
    match h.rest().await.as_slice() {
        [ProfileFrame::Result {
            status: ResultStatus::Failed,
            resume_rejected: true,
            error: Some(e),
            ..
        }] => assert_eq!(e.code, "DSH_PROFILE_RESUME_REJECTED"),
        other => panic!("{other:?}"),
    }
    task.await.unwrap();
}
