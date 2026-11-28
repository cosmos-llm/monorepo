//! A driver for `pi --mode rpc`: pi's JSON-lines commands and events.
//!
//! pi's RPC mode is not JSON-RPC. The host writes commands
//! (`{"id", "type": "prompt", ...}`), pi answers each with
//! `{"type": "response", "command", "success", "data"|"error"}`, and streams
//! events (`agent_start`, `turn_*`, `message_update`, `tool_execution_*`,
//! `agent_end`) with no id. A spec:
//!
//! ```json
//! {"id": "pi", "bins": ["pi"],
//!  "args": [{"args": ["--mode", "rpc"]}, {"args": ["--model", "{model}"]}],
//!  "prompt_delivery": {"methods": ["protocol"]},
//!  "stream_format": "pi_rpc", "resume": {"mode": "capture"},
//!  "steering": {"type": "rpc", "method": "steer"}}
//! ```
//!
//! [`crate::run()`] then does, for that spec:
//!
//! 1. `switch_session` to the stored session file when the turn resumes
//!    one. A refusal (or `cancelled: true`) keeps pi's new session, which
//!    gets [`ProtocolTurn::fallback_prompt`] after an
//!    `AgentEvent::SessionReseeded`.
//! 2. `prompt`, with each image inline as base64. `success: true` only
//!    means the prompt was accepted; the run ends at `agent_end` (or
//!    `agent_settled`), never at the reply. `success: false` fails the run;
//!    `disposition: "handled"` (a command pi ran itself) ends it at once.
//! 3. `get_state`, for the session file to resume next time
//!    ([`RunOutcome::session_id`]).
//! 4. With a [`SteerHandle`] and
//!    [`Steering::Rpc`] (method `steer`), each steered message is sent as
//!    `{"type": "steer", "message"}` while the run lasts.
//! 5. On cancellation, `clear_queue` (so queued messages do not run) and
//!    `abort`; the process is shut down if the run has not ended within
//!    [`DriverSettings::cancel_grace_ms`].
//! 6. pi stays up after `agent_end`, so the driver always ends it, by the
//!    rules in [`crate::driver`]: close stdin, grace, `SIGTERM`, kill.
//!
//! ## Dialogs
//!
//! pi's extensions ask the host questions (`extension_ui_request` with
//! `method` `confirm`, `select`, `input` or `editor`). Each becomes a
//! [`HumanInputRequest`] put through [`RunOptions::input`] (a
//! [`HumanInputGate`], which sends `InputRequested`/`InputResolved`):
//!
//! | pi | Request | Default (used when nobody can answer) |
//! |---|---|---|
//! | `confirm` | confirmation | `true` |
//! | `select` | choice of the options | the first option |
//! | `input`, `editor` | a string | the `prefill`, if any |
//!
//! A question with no answer and no default is answered `cancelled`.
//! Without a gate every question gets its default, as open-design's host
//! answers them. `notify`, `setStatus` and the other fire-and-forget
//! methods are not questions and are only passed through as `Raw`.
//!
//! [`RunOptions::input`]: crate::RunOptions::input
//! [`RunOutcome::session_id`]: crate::RunOutcome::session_id
//! [`DriverSettings::cancel_grace_ms`]: crate::DriverSettings::cancel_grace_ms
//! [`Steering::Rpc`]: crate::Steering::Rpc

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use cosmos_llm_tool::human_input::{
    HumanInputGate, HumanInputRequest, InputKind, NoAsker, OnTimeout,
};
use cosmos_llm_tool::AgentEvent;
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio::time::Instant;

use crate::driver::{describe, send, Got, Halt, Wire};
use crate::launch::{Invocation, ProtocolTurn};
use crate::normalize::pi::PiStream;
use crate::normalize::NormalizeOptions;
use crate::process::spawn;
use crate::run::{BackendError, RunOptions, RunOutcome};
use crate::steer::{SteerHandle, Steering};

/// Extension UI methods that expect no answer.
pub const FIRE_AND_FORGET: &[&str] = &[
    "notify",
    "setStatus",
    "setWidget",
    "setTitle",
    "set_editor_text",
];

/// The [`HumanInputRequest`] for one `extension_ui_request`, or `None` for a
/// method that asks nothing.
///
/// ```
/// use cosmos_llm_backend::pi_rpc::ui_request;
/// use serde_json::json;
///
/// let req = ui_request(&json!({
///     "type": "extension_ui_request", "id": "u1", "method": "select",
///     "title": "Allow?", "options": ["Allow", "Block"]
/// })).unwrap();
/// assert_eq!(req.default, Some(json!("Allow")));
/// assert!(ui_request(&json!({"type": "extension_ui_request", "id": "u2", "method": "notify"})).is_none());
/// ```
pub fn ui_request(v: &Value) -> Option<HumanInputRequest> {
    let id = v.get("id").and_then(Value::as_str)?;
    let method = v.get("method").and_then(Value::as_str)?;
    let title = v.get("title").and_then(Value::as_str).unwrap_or("pi asks");
    let mut req = match method {
        "confirm" => {
            let prompt = match v.get("message").and_then(Value::as_str) {
                Some(m) if !m.is_empty() => format!("{title}\n\n{m}"),
                _ => title.to_owned(),
            };
            HumanInputRequest::confirmation(id, prompt).with_default(json!(true))
        }
        "select" => {
            let options: Vec<String> = v
                .get("options")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|o| match o {
                    Value::String(s) => s.clone(),
                    o => o
                        .get("label")
                        .or_else(|| o.get("value"))
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_owned(),
                })
                .collect();
            let first = options.first().cloned();
            let req = HumanInputRequest::choice(id, title, options);
            match first {
                Some(f) => req.with_default(Value::String(f)),
                None => req,
            }
        }
        "input" | "editor" => {
            let req = HumanInputRequest::new(id, InputKind::Form, title)
                .with_schema(json!({"type": "string"}));
            match v.get("prefill").and_then(Value::as_str) {
                Some(p) => req.with_default(Value::String(p.to_owned())),
                None => req,
            }
        }
        _ => return None,
    };
    if let Some(ms) = v.get("timeout").and_then(Value::as_u64) {
        req = req.with_timeout(Duration::from_millis(ms), OnTimeout::Default);
    }
    Some(req.with_detail(v.clone()))
}

/// The `extension_ui_response` for an answer (`None`: cancelled).
fn ui_response(id: &str, method: &str, answer: Option<Value>) -> Value {
    match (method, answer) {
        ("confirm", Some(v)) => {
            json!({"type": "extension_ui_response", "id": id, "confirmed": v.as_bool().unwrap_or(false)})
        }
        (_, Some(Value::Null) | None) => {
            json!({"type": "extension_ui_response", "id": id, "cancelled": true})
        }
        (_, Some(v)) => json!({"type": "extension_ui_response", "id": id, "value": v}),
    }
}

/// What a command was, to read its response.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sent {
    Switch,
    Prompt,
    State,
    Other,
}

struct Session<'a> {
    wire: Wire,
    stream: PiStream,
    events: &'a mpsc::Sender<AgentEvent>,
    gate: Arc<HumanInputGate>,
    next_id: u64,
    pending: HashMap<String, Sent>,
    stage: &'static str,
    resumed: Option<bool>,
    grace_until: Option<Instant>,
    steer: Option<SteerHandle>,
    steer_method: Option<String>,
    steer_rx: Option<mpsc::UnboundedReceiver<String>>,
}

/// Runs one turn on `pi --mode rpc`. See the [module docs](self).
pub(crate) async fn run(
    inv: &Invocation,
    options: RunOptions,
    events: mpsc::Sender<AgentEvent>,
) -> Result<RunOutcome, BackendError> {
    let turn = inv.protocol.clone().ok_or_else(|| {
        BackendError::Protocol(format!(
            "{}: a pi RPC invocation needs a protocol turn (prompt_delivery [protocol])",
            inv.backend
        ))
    })?;
    let steer_method = match &inv.steering {
        Steering::Rpc { method } => Some(method.clone()),
        _ => None,
    };
    if let (Some(h), None) = (&options.steer, &steer_method) {
        h.unsupported();
    }
    let norm = NormalizeOptions::new(inv.backend.clone())
        .tool_names(options.tool_names.clone().unwrap_or_default())
        .emit_raw(options.emit_raw);
    let gate = options
        .input
        .clone()
        .unwrap_or_else(|| Arc::new(HumanInputGate::new(Arc::new(NoAsker))));
    let images = load_images(&inv.cwd, &turn).await?;
    let process = spawn(inv).await?;
    let cancel = options.cancel.clone().unwrap_or_default();
    let mut s = Session {
        wire: Wire::new(process, options.driver, cancel),
        stream: PiStream::new(norm),
        events: &events,
        gate,
        next_id: 0,
        pending: HashMap::new(),
        stage: "start",
        resumed: None,
        grace_until: None,
        steer: options.steer.clone(),
        steer_method,
        steer_rx: None,
    };

    let halt = s.drive(&turn, images).await.err();
    if let Some(h) = &s.steer {
        h.close();
    }
    let Session {
        wire,
        mut stream,
        stage,
        resumed,
        ..
    } = s;
    let cancelled = wire.cancelled();
    let exit = match &halt {
        Some(Halt::Silent | Halt::TimedOut | Halt::Io(_)) => wire.kill().await?,
        _ => wire.shutdown().await?,
    };
    if let Some(halt) = halt {
        match halt {
            Halt::Cancelled => stream.interrupt(),
            halt => {
                let (message, retry) = describe(stream.backend(), stage, halt, &exit.stderr_tail);
                stream.fail(message, retry);
            }
        }
    }
    send(&events, stream.take()).await;
    Ok(RunOutcome {
        exit,
        session_id: stream.session_id().map(str::to_owned),
        completed: stream.ended(),
        failed: stream.errored(),
        interrupted: cancelled,
        resumed,
        resume_rejected: false,
        #[cfg(feature = "acp")]
        approvals: Vec::new(),
    })
}

/// Reads the turn's images as pi's inline `{type: image, data, mimeType}`.
async fn load_images(cwd: &Path, turn: &ProtocolTurn) -> Result<Vec<Value>, BackendError> {
    let mut out = Vec::new();
    for image in &turn.images {
        let path = if image.is_absolute() {
            image.clone()
        } else {
            cwd.join(image)
        };
        let bytes = tokio::fs::read(&path).await.map_err(|e| {
            BackendError::Protocol(format!("could not read image {}: {e}", path.display()))
        })?;
        let mime = match path
            .extension()
            .and_then(|e| e.to_str())
            .map(str::to_ascii_lowercase)
            .as_deref()
        {
            Some("jpg" | "jpeg") => "image/jpeg",
            Some("gif") => "image/gif",
            Some("webp") => "image/webp",
            _ => "image/png",
        };
        out.push(json!({"type": "image", "data": base64(&bytes), "mimeType": mime}));
    }
    Ok(out)
}

/// Standard base64 with padding.
fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for (i, shift) in [18u32, 12, 6, 0].into_iter().enumerate() {
            if i <= chunk.len() {
                out.push(char::from(ALPHABET[((n >> shift) & 63) as usize]));
            } else {
                out.push('=');
            }
        }
    }
    out
}

impl Session<'_> {
    async fn drive(&mut self, turn: &ProtocolTurn, images: Vec<Value>) -> Result<(), Halt> {
        if let Some(path) = &turn.resume_session_id {
            self.stage = "switch_session";
            let r = self
                .command(
                    json!({"type": "switch_session", "sessionPath": path}),
                    Sent::Switch,
                    true,
                )
                .await?;
            let ok = r.get("success").and_then(Value::as_bool) == Some(true)
                && r.get("data")
                    .and_then(|d| d.get("cancelled"))
                    .and_then(Value::as_bool)
                    != Some(true);
            self.resumed = Some(ok);
        }
        let text = match (&turn.fallback_prompt, self.resumed) {
            (Some(full), Some(false)) => {
                send(
                    self.events,
                    vec![AgentEvent::SessionReseeded {
                        backend: self.stream.backend().to_owned(),
                        reasons: vec!["resume_rejected".to_owned()],
                    }],
                )
                .await;
                full.clone()
            }
            _ => turn.prompt.clone(),
        };

        self.stage = "prompt";
        let mut prompt = json!({"type": "prompt", "message": text});
        if !images.is_empty() {
            prompt["images"] = Value::Array(images);
        }
        if let (Some(h), Some(_)) = (&self.steer, &self.steer_method) {
            self.steer_rx = Some(h.open());
        }
        let r = self.command(prompt, Sent::Prompt, false).await?;
        if r.get("success").and_then(Value::as_bool) != Some(true) {
            let why = r
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("no reason given");
            return Err(Halt::Protocol(format!("prompt rejected: {why}")));
        }
        if r.get("data")
            .and_then(|d| d.get("disposition"))
            .and_then(Value::as_str)
            == Some("handled")
        {
            self.stream.handled();
        }
        self.send_command(json!({"type": "get_state"}), Sent::State)
            .await?;

        self.stage = "the run";
        while !self.stream.ended() {
            let got = {
                let steer = self.steer_method.is_some().then_some(&mut self.steer_rx);
                self.wire.next(self.grace_until, steer).await
            };
            self.handle(got, None).await?;
            self.flush().await;
        }
        self.flush().await;
        Ok(())
    }

    async fn send_command(&mut self, mut cmd: Value, kind: Sent) -> Result<String, Halt> {
        self.next_id += 1;
        let id = self.next_id.to_string();
        cmd["id"] = Value::String(id.clone());
        self.pending.insert(id.clone(), kind);
        self.wire.write(&cmd).await?;
        Ok(id)
    }

    /// Sends a command and handles everything until its response.
    async fn command(&mut self, cmd: Value, kind: Sent, timed: bool) -> Result<Value, Halt> {
        let id = self.send_command(cmd, kind).await?;
        let deadline = if timed {
            self.wire.settings().request().map(|d| Instant::now() + d)
        } else {
            None
        };
        loop {
            let wake = [deadline, self.grace_until].into_iter().flatten().min();
            let got = {
                let steer = (self.steer_method.is_some() && kind == Sent::Prompt)
                    .then_some(&mut self.steer_rx);
                self.wire.next(wake, steer).await
            };
            if let Some(r) = self.handle(got, Some(&id)).await? {
                self.flush().await;
                return Ok(r);
            }
            self.flush().await;
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return Err(Halt::TimedOut);
            }
        }
    }

    async fn handle(&mut self, got: Got, waiting: Option<&str>) -> Result<Option<Value>, Halt> {
        match got {
            Got::Msg(v) => match v.get("type").and_then(Value::as_str) {
                Some("response") => {
                    let id = match v.get("id") {
                        Some(Value::String(s)) => s.clone(),
                        Some(Value::Number(n)) => n.to_string(),
                        _ => String::new(),
                    };
                    if waiting == Some(id.as_str()) {
                        self.pending.remove(&id);
                        return Ok(Some(v));
                    }
                    match self.pending.remove(&id) {
                        Some(Sent::State) => {
                            if let Some(data) = v.get("data") {
                                let session = data
                                    .get("sessionFile")
                                    .or_else(|| data.get("sessionId"))
                                    .and_then(Value::as_str);
                                if let Some(s) = session {
                                    let s = s.to_owned();
                                    self.stream.set_session_id(&s);
                                }
                            }
                        }
                        _ => self.stream.raw(v),
                    }
                }
                Some("extension_ui_request") => self.ui(&v).await?,
                _ => self.stream.event(&v),
            },
            Got::Text(t) => self.stream.raw(Value::String(t)),
            Got::Eof => return Err(Halt::Eof),
            Got::Io(e) => return Err(Halt::Io(e)),
            Got::Silent => return Err(Halt::Silent),
            Got::Cancel => {
                if self.grace_until.is_none() {
                    self.stream.cancelling();
                    self.send_command(json!({"type": "clear_queue"}), Sent::Other)
                        .await?;
                    self.send_command(json!({"type": "abort"}), Sent::Other)
                        .await?;
                    self.grace_until = Some(Instant::now() + self.wire.settings().cancel_grace_d());
                }
            }
            Got::Steer(Some(text)) => {
                if let Some(method) = self.steer_method.clone() {
                    self.send_command(json!({"type": method, "message": text}), Sent::Other)
                        .await?;
                    self.flush().await;
                    send(self.events, vec![AgentEvent::InputDelivered { text }]).await;
                }
            }
            Got::Steer(None) => self.steer_rx = None,
            Got::Deadline => {
                if self.grace_until.is_some_and(|g| Instant::now() >= g) {
                    return Err(Halt::Cancelled);
                }
            }
        }
        Ok(None)
    }

    /// Answers one dialog through the gate.
    async fn ui(&mut self, v: &Value) -> Result<(), Halt> {
        let Some(req) = ui_request(v) else {
            self.stream.raw(v.clone());
            return Ok(());
        };
        let method = v
            .get("method")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        self.flush().await;
        let answer = {
            let ask = self.gate.request(&req, Some(self.events));
            let cancel = self.wire.cancel_token().clone();
            tokio::select! {
                biased;
                () = cancel.cancelled() => None,
                r = ask => r.ok().and_then(|r| r.values),
            }
        };
        self.wire.touch();
        self.wire
            .write(&ui_response(&req.id, &method, answer))
            .await?;
        Ok(())
    }

    async fn flush(&mut self) {
        send(self.events, self.stream.take()).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_matches_the_rfc_vectors() {
        for (input, want) in [
            ("", ""),
            ("f", "Zg=="),
            ("fo", "Zm8="),
            ("foo", "Zm9v"),
            ("foob", "Zm9vYg=="),
            ("fooba", "Zm9vYmE="),
            ("foobar", "Zm9vYmFy"),
        ] {
            assert_eq!(base64(input.as_bytes()), want);
        }
    }

    #[test]
    fn answers_take_the_shape_of_the_method() {
        assert_eq!(
            ui_response("u", "confirm", Some(json!(true))),
            json!({"type": "extension_ui_response", "id": "u", "confirmed": true})
        );
        assert_eq!(
            ui_response("u", "select", Some(json!("Allow"))),
            json!({"type": "extension_ui_response", "id": "u", "value": "Allow"})
        );
        assert_eq!(
            ui_response("u", "input", None),
            json!({"type": "extension_ui_response", "id": "u", "cancelled": true})
        );
    }
}
