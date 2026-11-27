//! Exporter behaviour from `lib/TODO/-1125`, all offline.

use std::collections::VecDeque;

use cosmos_llm_observe::export::langfuse::{HttpResponse, HttpTransport, LangfuseExporter};
use cosmos_llm_observe::export::{jsonl, Shadow, ShadowMode};
use cosmos_llm_observe::{
    Delivery, DropReason, ExportBatch, ExportHub, Exporter, Feedback, JsonlExporter,
    MemoryExporter, ObservationKind, Redactor, ShadowOutcome, TraceEvent,
};
use serde_json::{json, Value};

fn batch(n: u64) -> ExportBatch {
    let events = (0..n)
        .map(|seq| {
            TraceEvent::new(
                "run-1",
                seq,
                ObservationKind::TaskRun,
                "run-1",
                "note",
                json!({"seq": seq}),
            )
        })
        .collect();
    ExportBatch::masked(&Redactor::builtin(), events).0
}

/// Replays canned responses and records what was posted.
struct Fake {
    responses: VecDeque<Result<HttpResponse, String>>,
    posts: Vec<Value>,
}

impl Fake {
    fn new(responses: Vec<Result<(u16, Value), String>>) -> Self {
        Self {
            responses: responses
                .into_iter()
                .map(|r| r.map(|(status, body)| HttpResponse { status, body }))
                .collect(),
            posts: Vec::new(),
        }
    }
}

impl HttpTransport for Fake {
    fn post_json(&mut self, _path: &str, body: &Value) -> Result<HttpResponse, String> {
        self.posts.push(body.clone());
        self.responses
            .pop_front()
            .unwrap_or_else(|| Err("no more responses".into()))
    }
}

#[test]
fn a_207_drops_only_the_failed_event() {
    let b = batch(3);
    let ids = b.ids();
    let fake = Fake::new(vec![Ok((
        207,
        json!({
            "successes": [{"id": ids[0], "status": 201}, {"id": ids[2], "status": 201}],
            "errors": [{"id": ids[1], "status": 400, "message": "invalid body"}]
        }),
    ))]);
    let mut exporter = LangfuseExporter::new(fake);
    let out = exporter.export(&b);

    assert_eq!(out.len(), 3);
    assert!(out[0].is_delivered() && out[2].is_delivered());
    assert_eq!(
        out[1],
        Delivery::Dropped {
            id: ids[1].clone(),
            reason: DropReason::Rejected {
                status: Some(400),
                message: "invalid body".into()
            }
        }
    );
    assert_eq!(exporter.transport().posts.len(), 1, "a 207 is not retried");
}

#[test]
fn only_429_and_5xx_are_retried() {
    let fake = Fake::new(vec![
        Ok((503, Value::Null)),
        Ok((429, Value::Null)),
        Ok((200, json!({}))),
    ]);
    let mut exporter = LangfuseExporter::new(fake);
    let b = batch(2);
    assert!(exporter.export(&b).iter().all(Delivery::is_delivered));
    assert_eq!(exporter.transport().posts.len(), 3);
    assert_eq!(exporter.state().records[&b.ids()[0]].attempts, 3);

    // Delivered ids are not sent again.
    exporter.export(&b);
    assert_eq!(exporter.transport().posts.len(), 3);

    let mut bad = LangfuseExporter::new(Fake::new(vec![Ok((401, json!({"message": "bad key"})))]));
    let out = bad.export(&batch(1));
    assert!(matches!(
        &out[0],
        Delivery::Dropped { reason: DropReason::Rejected { status: Some(401), message }, .. }
            if message == "bad key"
    ));
    assert_eq!(bad.transport().posts.len(), 1);

    let mut down = LangfuseExporter::new(Fake::new(vec![
        Ok((500, Value::Null)),
        Ok((502, Value::Null)),
    ]))
    .max_attempts(2);
    let out = down.export(&batch(1));
    assert!(matches!(
        out[0],
        Delivery::Dropped {
            reason: DropReason::RetriesExhausted {
                status: 502,
                attempts: 2
            },
            ..
        }
    ));

    let mut offline = LangfuseExporter::new(Fake::new(vec![Err("connection refused".into())]));
    assert!(matches!(
        offline.export(&batch(1))[0],
        Delivery::Dropped {
            reason: DropReason::Transport { .. },
            ..
        }
    ));
}

/// The JSONL mapping with one field renamed: a migration gone wrong.
struct Renamed(MemoryExporter);

impl Exporter for Renamed {
    fn name(&self) -> &str {
        "renamed"
    }
    fn render(&self, batch: &ExportBatch) -> Result<Value, String> {
        let mut v = self.0.render(batch)?;
        for e in v.as_array_mut().unwrap() {
            let t = e["event_type"].take();
            e.as_object_mut().unwrap().remove("event_type");
            e["name"] = t;
        }
        Ok(v)
    }
    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        self.0.export(batch)
    }
}

#[test]
fn shadow_reports_a_changed_mapping_and_sends_nothing_to_the_candidate() {
    let primary = MemoryExporter::new();
    let candidate = MemoryExporter::new();
    let mut shadow = Shadow::new(primary.clone(), Renamed(candidate.clone()));

    let out = shadow.export(&batch(2));
    assert!(out.iter().all(Delivery::is_delivered));
    assert_eq!(primary.events().len(), 2);
    assert_eq!(candidate.export_calls(), 0, "dual mode never sends");

    let ShadowOutcome::Mismatch { diff } = &shadow.outcomes()[0] else {
        panic!("expected a mismatch, got {:?}", shadow.outcomes());
    };
    let paths: Vec<&str> = diff.iter().map(|d| d.path.as_str()).collect();
    assert_eq!(
        paths,
        ["/0/event_type", "/0/name", "/1/event_type", "/1/name"]
    );

    // Once switched over, only the candidate sends.
    let mut done =
        Shadow::new(primary.clone(), Renamed(candidate.clone())).with_mode(ShadowMode::Candidate);
    done.export(&batch(1));
    assert_eq!(candidate.events().len(), 1);
    assert_eq!(primary.export_calls(), 1);
}

#[test]
fn feedback_goes_through_every_exporter() {
    let a = MemoryExporter::new().named("a");
    let b = MemoryExporter::new().named("b");
    let mut hub = ExportHub::new().with(a.clone()).with(b.clone());
    let report = hub.record_feedback(
        &Feedback::new(
            "run-1",
            1.0,
            Some("token ghp_0123456789abcdefghijklmnopqrstuvwxyzAB".into()),
        ),
        &Redactor::builtin(),
    );
    assert_eq!(report.len(), 2);
    for m in [a, b] {
        let e = &m.events()[0];
        assert_eq!(e.body["reason"], "token [REDACTED:github]");
        assert_eq!(e.body["value"], 1.0);
    }
    // Scoring again under the same name keeps the id: a store replaces it.
    assert_eq!(
        Feedback::thumbs("run-1", false, None).id(),
        Feedback::thumbs("run-1", true, None).id()
    );
}

#[test]
fn the_jsonl_header_is_first() {
    let mut out = JsonlExporter::new(Vec::new());
    out.export(&batch(2));
    let text = String::from_utf8(out.into_inner()).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines[0], jsonl::header());
    let first: TraceEvent = serde_json::from_str(lines[1]).unwrap();
    assert_eq!(first.seq, 0);
}

#[cfg(feature = "agent")]
mod agent {
    use super::*;
    use cosmos_llm_observe::events::EventRedactor;
    use cosmos_llm_observe::trace::TraceBuilder;
    use cosmos_llm_observe::PayloadPolicy;
    use cosmos_llm_tool::{AgentEvent, ToolOutcome};

    fn run() -> Vec<AgentEvent> {
        vec![
            AgentEvent::TurnStarted { turn: 1 },
            AgentEvent::TextDelta {
                text: "Mailing bob@exa".into(),
            },
            AgentEvent::TextDelta {
                text: "mple.com now".into(),
            },
            AgentEvent::ToolCallStarted {
                call_id: "c1".into(),
                name: "mcp__crm__send".into(),
                origin: cosmos_llm_tool::ToolOrigin::Native,
            },
            AgentEvent::ToolCallReady {
                call_id: "c1".into(),
                name: "mcp__crm__send".into(),
                input: json!({"to": "bob@example.com", "body": "salary is 1"}),
                origin: cosmos_llm_tool::ToolOrigin::Native,
            },
            AgentEvent::ToolStarted {
                call_id: "c1".into(),
            },
            AgentEvent::ToolFinished {
                call_id: "c1".into(),
                result: ToolOutcome::text("sent to bob@example.com"),
            },
            AgentEvent::TurnFinished {
                turn: 1,
                stop: cosmos_llm_tool::TurnStop::ToolUse,
            },
        ]
    }

    fn build() -> ExportBatch {
        let r = EventRedactor::new(Redactor::builtin(), PayloadPolicy::builtin());
        let mut t = TraceBuilder::new("run-1", r);
        for e in run() {
            t.push(&e);
        }
        t.take_batch()
    }

    #[test]
    fn re_exporting_a_run_gives_the_same_ids() {
        let first = build();
        let second = build();
        assert_eq!(first.ids(), second.ids());
        // Timestamps may differ; ids do not depend on them.
        let memory = MemoryExporter::new();
        let mut sink = memory.clone();
        sink.export(&first);
        sink.export(&second);
        assert_eq!(memory.events().len(), first.len());
    }

    #[test]
    fn nothing_unredacted_reaches_the_file() {
        let mut out = JsonlExporter::new(Vec::new());
        assert!(out.export(&build()).iter().all(Delivery::is_delivered));
        let text = String::from_utf8(out.into_inner()).unwrap();
        assert!(!text.contains("bob@example.com"), "{text}");
        assert!(!text.contains("salary"));
        assert!(!text.contains("crm"), "unlisted tool names are not echoed");
        // The split address was merged before redaction.
        assert!(text.contains("Mailing [REDACTED:email] now"));
    }
}
