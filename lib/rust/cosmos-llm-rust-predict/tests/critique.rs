//! `Critique` against scripted author and judge models, and the host side of
//! a one-call critique transcript.
//!
//! Set `COSMOS_BLESS=1` to regenerate the golden files.

use std::collections::VecDeque;
use std::fmt::Debug;
use std::sync::{Arc, Mutex};

use cosmos_llm_adapter::Message;
use cosmos_llm_evaluate::panel::{
    CritiqueStatus, Decision, Fallback, JudgeSpec, Panel, PanelWarning,
};
use cosmos_llm_predict::critique::{
    critique_grammar, judge_signature, parse_transcript, Transcript, CANDIDATE_FIELD,
};
use cosmos_llm_predict::{
    repair_inputs, CallOptions, Completion, Critique, LanguageModel, Module, Predict, PredictError,
    Usage,
};
use cosmos_llm_signature::Signature;
use futures_util::future::BoxFuture;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Map, Value};

const TRANSCRIPT: &str = include_str!("fixtures/critique_transcript.txt");

enum Reply {
    Text(String),
    Truncated,
    Refused,
    Fail,
}

#[derive(Default)]
struct Scripted {
    replies: Mutex<VecDeque<Reply>>,
    seen: Mutex<Vec<Vec<Message>>>,
}

impl Scripted {
    fn new(replies: Vec<Reply>) -> Arc<Self> {
        Arc::new(Self {
            replies: Mutex::new(replies.into()),
            seen: Mutex::default(),
        })
    }

    fn calls(&self) -> usize {
        self.seen.lock().unwrap().len()
    }

    fn prompt(&self, index: usize) -> String {
        self.seen.lock().unwrap()[index]
            .iter()
            .map(|m| m.content.clone())
            .collect::<Vec<_>>()
            .join("\n")
    }
}

impl LanguageModel for Scripted {
    fn complete<'a>(
        &'a self,
        messages: &'a [Message],
        _options: &'a CallOptions,
    ) -> BoxFuture<'a, Result<Completion, PredictError>> {
        self.seen.lock().unwrap().push(messages.to_vec());
        let reply = self.replies.lock().unwrap().pop_front();
        Box::pin(async move {
            match reply {
                Some(Reply::Text(text)) => Ok(Completion {
                    text,
                    usage: Some(Usage {
                        prompt_tokens: 100,
                        completion_tokens: 10,
                        cost: None,
                    }),
                    finish_reason: Some("stop".to_owned()),
                }),
                Some(Reply::Truncated) => Err(PredictError::Truncated {
                    max_tokens: Some(64),
                    completion: "[[ ## score ## ]]\n9".to_owned(),
                }),
                Some(Reply::Refused) => Err(PredictError::Refused {
                    reason: "content_filter".to_owned(),
                }),
                Some(Reply::Fail) | None => Err(PredictError::Model("unavailable".into())),
            }
        })
    }

    fn identity(&self) -> String {
        "scripted".to_owned()
    }
}

fn draft(text: &str) -> Reply {
    Reply::Text(format!("[[ ## copy ## ]]\n{text}\n\n[[ ## done ## ]]"))
}

fn verdict(score: f64, must_fix: &[&str], notes: &str) -> Reply {
    Reply::Text(format!(
        "[[ ## score ## ]]\n{score}\n\n[[ ## must_fix ## ]]\n{}\n\n[[ ## notes ## ]]\n{notes}\n\n[[ ## done ## ]]",
        json!(must_fix)
    ))
}

fn panel() -> Panel {
    Panel::new(vec![
        JudgeSpec::new("critic", 0.6).rubric("Is it clear and specific?"),
        JudgeSpec::new("copy", 0.4).dimensions(["tone", "length"]),
    ])
}

fn author(model: &Arc<Scripted>) -> Predict {
    let sig = repair_inputs(&Signature::parse("brief -> copy").unwrap()).unwrap();
    let model: Arc<dyn LanguageModel> = model.clone();
    Predict::new(sig, model)
}

fn judge(model: &Arc<Scripted>) -> Predict {
    let model: Arc<dyn LanguageModel> = model.clone();
    Predict::new(judge_signature(), model)
}

fn critique(
    panel: Panel,
    writer: &Arc<Scripted>,
    critic: &Arc<Scripted>,
    copy: &Arc<Scripted>,
) -> Critique<Predict> {
    Critique::new(author(writer), panel, "copy")
        .unwrap()
        .judge("critic", judge(critic))
        .unwrap()
        .judge("copy", judge(copy))
        .unwrap()
}

fn inputs() -> Map<String, Value> {
    json!({ "brief": "launch page for a build tool" })
        .as_object()
        .unwrap()
        .clone()
}

#[tokio::test]
async fn revises_on_a_blocker_then_ships() {
    let writer = Scripted::new(vec![
        draft("Builds, faster."),
        draft("Builds in four minutes."),
    ]);
    let critic = Scripted::new(vec![
        verdict(8.5, &["Say how much faster."], "Vague."),
        verdict(9.0, &[], "Specific now."),
    ]);
    let copy = Scripted::new(vec![verdict(8.5, &[], "Fine."), verdict(8.0, &[], "")]);
    let critique = critique(panel(), &writer, &critic, &copy);

    let result = critique
        .run(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    let report = &result.report;
    assert_eq!(report.status, CritiqueStatus::Converged);
    assert_eq!(report.chosen, Some(2));
    assert_eq!(report.rounds[0].composite, Some(8.5));
    assert_eq!(
        report.rounds[0].decision,
        Decision::Revise,
        "8.5 with a must-fix revises"
    );
    assert_eq!(report.rounds[1].composite, Some(8.6));
    assert_eq!(result.drafts.len(), 2);

    // The judges saw the draft and their seat; the author saw the blockers.
    let judged = critic.prompt(0);
    assert!(judged.contains("Builds, faster."), "{judged}");
    assert!(judged.contains("Is it clear and specific?"));
    assert!(copy.prompt(0).contains("tone"));
    let revision = writer.prompt(1);
    assert!(
        revision.contains("- [critic] Say how much faster."),
        "{revision}"
    );
    assert!(revision.contains("Builds, faster."));

    let prediction = result.prediction.unwrap();
    assert_eq!(prediction.values["copy"], "Builds in four minutes.");
    assert_eq!(prediction.meta["critique"]["status"]["type"], "converged");
    assert_eq!(prediction.usage.unwrap().prompt_tokens, 600, "six calls");
}

#[tokio::test]
async fn a_truncated_or_refused_judge_is_not_a_verdict() {
    let writer = Scripted::new(vec![draft("Builds in four minutes.")]);
    let critic = Scripted::new(vec![Reply::Truncated]);
    let copy = Scripted::new(vec![verdict(9.0, &[], "")]);
    let result = critique(panel(), &writer, &critic, &copy)
        .run(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    let round = &result.report.rounds[0];
    assert_eq!(round.judgments.len(), 1);
    assert_eq!(round.composite, Some(9.0), "re-normalized over copy alone");
    let PanelWarning::JudgeFailed { role, reason } = &round.warnings[0] else {
        panic!("{:?}", round.warnings);
    };
    assert_eq!(role, "critic");
    assert!(reason.contains("cut off"), "{reason}");

    // With every judge refused there is no verdict, so nothing ships.
    let writer = Scripted::new(vec![draft("a"), draft("b")]);
    let critic = Scripted::new(vec![Reply::Refused, Reply::Refused]);
    let copy = Scripted::new(vec![Reply::Fail, Reply::Truncated]);
    let result = critique(panel().max_rounds(2), &writer, &critic, &copy)
        .run(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert!(result.report.rounds.iter().all(|r| r.composite.is_none()));
    assert_ne!(result.report.status, CritiqueStatus::Converged);
    assert_eq!(
        result.report.rounds[0].warnings.len(),
        2,
        "{:?}",
        result.report.rounds[0].warnings
    );
}

#[tokio::test]
async fn no_convergence_falls_back_or_fails() {
    let script = || {
        (
            Scripted::new(vec![draft("one"), draft("two"), draft("three")]),
            Scripted::new(vec![
                verdict(7.0, &[], ""),
                verdict(7.5, &[], ""),
                verdict(7.5, &[], ""),
            ]),
            Scripted::new(vec![
                verdict(7.0, &[], ""),
                verdict(7.5, &[], ""),
                verdict(7.5, &[], ""),
            ]),
        )
    };
    let (writer, critic, copy) = script();
    let prediction = critique(panel(), &writer, &critic, &copy)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(
        prediction.values["copy"], "three",
        "ties go to the later round"
    );
    assert_eq!(prediction.meta["critique"]["status"]["kind"], "ship_best");

    let (writer, critic, copy) = script();
    let err = critique(panel().fallback(Fallback::Fail), &writer, &critic, &copy)
        .forward(&inputs(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(
        matches!(err, PredictError::NotConverged { rounds: 3, best: Some(b) } if b == 7.5),
        "{err}"
    );
}

#[tokio::test]
async fn an_author_failure_after_round_one_stops_with_what_is_in_hand() {
    let writer = Scripted::new(vec![draft("one"), Reply::Fail]);
    let critic = Scripted::new(vec![verdict(6.0, &["More detail."], "")]);
    let copy = Scripted::new(vec![verdict(6.0, &[], "")]);
    let result = critique(panel(), &writer, &critic, &copy)
        .run(&inputs(), &CallOptions::default())
        .await
        .unwrap();
    assert_eq!(result.report.rounds.len(), 1);
    assert!(result
        .report
        .stopped
        .as_deref()
        .unwrap()
        .contains("round 2"));
    assert_eq!(result.prediction.unwrap().values["copy"], "one");

    let writer = Scripted::new(vec![Reply::Truncated]);
    let err = critique(panel(), &writer, &critic, &copy)
        .run(&inputs(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(matches!(err, PredictError::Truncated { .. }));
    assert_eq!(critic.calls(), 1, "no judging without a draft");
}

#[test]
fn seating_is_checked() {
    let writer = Scripted::new(vec![]);
    let err = Critique::new(author(&writer), panel(), "copy")
        .unwrap()
        .judge("brand", judge(&writer))
        .err()
        .unwrap();
    assert!(err.to_string().contains("'brand' is not on the panel"));
    assert!(Critique::new(author(&writer), panel().max_rounds(0), "copy").is_err());
    let sig = judge_signature();
    assert!(sig.field(CANDIDATE_FIELD).unwrap().is_input());
    assert!(sig.field("must_fix").unwrap().is_output());
}

#[tokio::test]
async fn a_panel_with_no_weighted_judge_is_rejected_at_run_time() {
    let writer = Scripted::new(vec![draft("x")]);
    let critique = Critique::new(author(&writer), panel(), "copy").unwrap();
    let err = critique
        .run(&inputs(), &CallOptions::default())
        .await
        .unwrap_err();
    assert!(matches!(err, PredictError::Config(_)));
    assert_eq!(writer.calls(), 0);
}

fn theater() -> Panel {
    Panel::new(vec![
        JudgeSpec::new("designer", 0.0),
        JudgeSpec::new("critic", 0.4),
        JudgeSpec::new("brand", 0.2),
        JudgeSpec::new("a11y", 0.2),
        JudgeSpec::new("copy", 0.2),
    ])
}

fn transcript() -> Transcript {
    parse_transcript(&theater(), TRANSCRIPT).unwrap()
}

fn check<T>(name: &str, json: &str, trongo: &str, want: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    use cosmos_llm_evaluate::trongo::{from_trongo, to_trongo};
    if std::env::var_os("COSMOS_BLESS").is_some() {
        let dir = format!("{}/tests/golden", env!("CARGO_MANIFEST_DIR"));
        let pretty = serde_json::to_string_pretty(want).unwrap() + "\n";
        std::fs::write(format!("{dir}/{name}.json"), pretty).unwrap();
        std::fs::write(
            format!("{dir}/{name}.trongo"),
            to_trongo(want).unwrap() + "\n",
        )
        .unwrap();
        return;
    }
    let ir: T = serde_json::from_str(json).unwrap();
    assert_eq!(&ir, want, "{name}.json");
    let ir: T = from_trongo(trongo).unwrap();
    assert_eq!(&ir, want, "{name}.trongo");
    let back: T = from_trongo(&to_trongo(&ir).unwrap()).unwrap();
    assert_eq!(&back, want);
}

#[test]
fn transcript_golden() {
    check(
        "critique_transcript",
        include_str!("golden/critique_transcript.json"),
        include_str!("golden/critique_transcript.trongo"),
        &transcript(),
    );
}

#[test]
fn the_host_rescores_a_one_call_transcript() {
    let t = transcript();
    let rounds = &t.report.rounds;
    assert_eq!(rounds.len(), 2, "the repeated round 1 is ignored");
    assert_eq!(t.warnings, [PanelWarning::RoundNotOpen { round: 1 }]);

    // Round 1: only the critic scored; contrast 14 was clamped by the parser.
    assert_eq!(rounds[0].composite, Some(6.4));
    assert_eq!(rounds[0].must_fix_count, 2);
    assert_eq!(rounds[0].judgments[1].dims["contrast"], 10.0);
    assert!(rounds[0].warnings.contains(&PanelWarning::UnknownRole {
        role: "intern".into()
    }));
    assert!(rounds[0]
        .warnings
        .contains(&PanelWarning::CompositeMismatch {
            round: 1,
            claimed: 6.26,
            actual: Some(6.4)
        }));

    // Round 2: (8.6*0.4 + 8*0.2) / 0.6 = 8.4, not the claimed 8.6.
    assert_eq!(rounds[1].composite, Some(8.4));
    assert_eq!(rounds[1].decision, Decision::Ship);
    assert_eq!(
        rounds[1].warnings,
        [PanelWarning::CompositeMismatch {
            round: 2,
            claimed: 8.6,
            actual: Some(8.4)
        }],
        "the SHIP claim of 8.4 matches"
    );

    assert_eq!(t.report.status, CritiqueStatus::Converged);
    let ship = t.ship.as_ref().unwrap();
    assert_eq!(ship.round, 2);
    assert_eq!(ship.summary, "Moved the wordmark, fixed contrast.");
    assert!(t.final_artifact().unwrap().contains("</ARTIFACT></SHIP>"));
    assert!(t.artifacts[&1].contains("class=\"cta\""));
    assert!(!t.parser_warnings.is_empty());
}

#[test]
fn a_ship_for_a_round_that_never_closed_is_dropped() {
    let reply = r#"<CRITIQUE_RUN scale="10">
  <ROUND n="1">
    <PANELIST role="designer"><ARTIFACT mime="text/plain">draft one</ARTIFACT></PANELIST>
    <PANELIST role="critic" score="9"><MUST_FIX>Cite a source.</MUST_FIX></PANELIST>
    <ROUND_END n="1" decision="ship"></ROUND_END>
  </ROUND>
  <ROUND n="2">
    <PANELIST role="critic" score="10"></PANELIST>
  </ROUND>
  <SHIP round="2" composite="10"><ARTIFACT mime="text/plain">draft two</ARTIFACT></SHIP>
</CRITIQUE_RUN>"#;
    let t = parse_transcript(&theater(), reply).unwrap();
    assert_eq!(t.report.rounds.len(), 1, "round 2 never closed");
    assert_eq!(
        t.report.rounds[0].decision,
        Decision::Revise,
        "the model said ship; a blocker says otherwise"
    );
    assert_eq!(t.warnings, [PanelWarning::RoundNotOpen { round: 2 }]);
    assert_eq!(t.ship, None);
    assert_eq!(
        t.report.status,
        CritiqueStatus::Fallback {
            kind: Fallback::ShipBest
        }
    );
    assert_eq!(t.final_artifact(), Some("draft one"));
}

#[test]
fn the_grammar_takes_its_roles_from_the_panel() {
    let grammar = critique_grammar(&panel());
    assert!(grammar.validate().is_ok());
    let role = &grammar.tag("PANELIST").unwrap().attrs[0];
    let ty = serde_json::to_value(&role.ty).unwrap();
    assert_eq!(ty["values"], json!(["critic", "copy"]));
}
