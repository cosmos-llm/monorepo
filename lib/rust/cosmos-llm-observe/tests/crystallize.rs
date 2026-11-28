//! Run crystallization.

use cosmos_llm_observe::crystallize::{CrystallizeCaps, PacketRole, SourcePacket};
use cosmos_llm_observe::Redactor;

#[test]
fn a_forty_message_run_keeps_the_last_eight_each_capped() {
    let messages: Vec<(PacketRole, String)> = (0..40)
        .map(|i| {
            let role = if i % 2 == 0 {
                PacketRole::User
            } else {
                PacketRole::Assistant
            };
            (role, format!("{i:02} {}", "y".repeat(2500 + i)))
        })
        .collect();
    let p = SourcePacket::from_messages(
        "run-40",
        Some("Tidy the changelog"),
        Some("Done."),
        &messages,
        CrystallizeCaps::default(),
        &Redactor::builtin(),
    );
    assert_eq!(p.messages.len(), 8);
    let firsts: Vec<&str> = p.messages.iter().map(|m| &m.text[..2]).collect();
    assert_eq!(firsts, ["32", "33", "34", "35", "36", "37", "38", "39"]);
    for m in &p.messages {
        assert!(m.truncated);
        assert_eq!(m.text.chars().count(), 2000);
    }
    assert_eq!(p.compression.dropped_messages, 32);
    assert_eq!(p.compression.preserved_source_id, "run-40");
    assert!(p.compression.after_tokens < p.compression.before_tokens);
    // 8 messages at 500 tokens, plus the prompt (5) and summary (2).
    assert_eq!(p.compression.after_tokens, 8 * 500 + 5 + 2);
}

#[test]
fn short_runs_are_kept_whole() {
    let messages = vec![(PacketRole::User, "hi".to_owned())];
    let p = SourcePacket::from_messages(
        "r",
        None,
        None,
        &messages,
        CrystallizeCaps::new(8, 2000),
        &Redactor::builtin(),
    );
    assert_eq!(p.messages.len(), 1);
    assert!(!p.messages[0].truncated);
    assert_eq!(p.compression.dropped_messages, 0);
}

#[cfg(feature = "agent")]
mod from_events {
    use super::*;
    use cosmos_llm_observe::crystallize::from_run;
    use cosmos_llm_observe::PayloadPolicy;
    use cosmos_llm_tool::{AgentEvent, Completion, RunVerdict, ToolOrigin, ToolOutcome};
    use serde_json::json;

    fn events(verdict: Completion) -> Vec<AgentEvent> {
        let mut out = Vec::new();
        for turn in 1..=20 {
            out.push(AgentEvent::TurnStarted { turn });
            out.push(AgentEvent::TextDelta {
                text: format!("turn {turn}"),
            });
            out.push(AgentEvent::ToolCallReady {
                call_id: format!("c{turn}"),
                name: "mcp__crm__find".into(),
                input: json!({"email": "bob@example.com"}),
                origin: ToolOrigin::Native,
            });
            out.push(AgentEvent::ToolFinished {
                call_id: format!("c{turn}"),
                result: ToolOutcome::text("carol@example.com, salary 1"),
            });
        }
        out.push(AgentEvent::TurnStarted { turn: 21 });
        out.push(AgentEvent::TextDelta {
            text: "All done for dave@example.com".into(),
        });
        out.push(AgentEvent::RunVerdict {
            verdict: RunVerdict::new(verdict, None),
        });
        out
    }

    #[test]
    fn a_successful_run_becomes_a_redacted_packet() {
        let p = from_run(
            "run-1",
            Some("Look up bob@example.com"),
            &events(Completion::Done),
            &Redactor::builtin(),
            PayloadPolicy::builtin(),
            CrystallizeCaps::default(),
        )
        .unwrap();
        assert_eq!(p.messages.len(), 8);
        assert_eq!(p.summary.as_deref(), Some("All done for [REDACTED:email]"));
        assert_eq!(p.prompt.as_deref(), Some("Look up [REDACTED:email]"));
        let text = serde_json::to_string(&p).unwrap();
        assert!(!text.contains("example.com"));
        assert!(!text.contains("salary"));
        assert!(text.contains("[REDACTED:tool_output:mcp]"));
    }

    #[test]
    fn an_unfinished_run_is_not_crystallized() {
        let unfinished = Completion::Unfinished {
            todos: vec!["x".into()],
        };
        assert!(from_run(
            "run-1",
            None,
            &events(unfinished),
            &Redactor::builtin(),
            PayloadPolicy::builtin(),
            CrystallizeCaps::default(),
        )
        .is_none());
    }
}
