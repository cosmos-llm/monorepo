//! The tagged stream parser against a critique-format grammar: golden IRs,
//! chunking independence, byte caps, CDATA, and soft versus fatal problems.
//!
//! Set `COSMOS_BLESS=1` to regenerate the `.trongo` golden files, and
//! `COSMOS_BLESS_JSON=1` to regenerate `critique_events.json` (the grammar's
//! JSON is hand-written).

use std::fmt::Debug;

use cosmos_llm_adapter::tagged::{
    AttrRef, AttrSpec, AttrType, ParserWarning, TagSpec, TaggedEvent, TaggedGrammar,
    TaggedParseError, TaggedStreamParser, WarningKind,
};
use serde::{de::DeserializeOwned, Serialize};
use serde_json::json;

const HAPPY: &str = include_str!("fixtures/critique/happy.txt");

fn scaled() -> AttrType {
    AttrType::scaled(Some(0.0), AttrRef::new("CRITIQUE_RUN", "scale"))
}

fn count() -> AttrType {
    AttrType::integer(Some(0), None)
}

fn ordinal() -> AttrType {
    AttrType::integer(Some(1), None)
}

/// The open-design critique v1 format, as one grammar instance.
fn critique() -> TaggedGrammar {
    TaggedGrammar::new(["CRITIQUE_RUN"])
        .with_required_top("CRITIQUE_RUN")
        .with_max_tag_bytes(512)
        .with_tag(
            TagSpec::children("CRITIQUE_RUN", ["ROUND", "SHIP"])
                .with_attr(AttrSpec::new("version", ordinal()))
                .with_attr(AttrSpec::new("maxRounds", ordinal()))
                .with_attr(AttrSpec::new("threshold", scaled()))
                .with_attr(AttrSpec::new("scale", AttrType::number(Some(1.0), None)).required())
                .with_max_count(1),
        )
        .with_tag(
            TagSpec::children("ROUND", ["PANELIST", "ROUND_END"])
                .with_attr(AttrSpec::new("n", ordinal()).required()),
        )
        .with_tag(
            TagSpec::children("PANELIST", ["NOTES", "ARTIFACT", "DIM", "MUST_FIX"])
                .with_attr(
                    AttrSpec::new(
                        "role",
                        AttrType::one_of(["designer", "critic", "brand", "a11y", "copy"]),
                    )
                    .required(),
                )
                .with_attr(AttrSpec::new("score", scaled()))
                .with_attr(AttrSpec::new("must_fix", count()))
                .with_max_bytes(4096),
        )
        .with_tag(TagSpec::text("NOTES"))
        .with_tag(
            TagSpec::text("DIM")
                .with_attr(AttrSpec::new("name", AttrType::String).required())
                .with_attr(AttrSpec::new("score", scaled()).required()),
        )
        .with_tag(TagSpec::text("MUST_FIX"))
        .with_tag(
            TagSpec::raw("ARTIFACT")
                .with_attr(AttrSpec::new("mime", AttrType::String).required())
                .non_empty(),
        )
        .with_tag(
            TagSpec::children("ROUND_END", ["REASON"])
                .with_attr(AttrSpec::new("n", ordinal()).required())
                .with_attr(AttrSpec::new("composite", scaled()))
                .with_attr(AttrSpec::new("must_fix", count()))
                .with_attr(
                    AttrSpec::new("decision", AttrType::one_of(["continue", "ship"])).required(),
                )
                .with_max_bytes(4096),
        )
        .with_tag(TagSpec::text("REASON"))
        .with_tag(
            TagSpec::children("SHIP", ["ARTIFACT", "SUMMARY"])
                .with_attr(AttrSpec::new("round", ordinal()))
                .with_attr(AttrSpec::new("composite", scaled()))
                .with_attr(AttrSpec::new(
                    "status",
                    AttrType::one_of(["shipped", "below_threshold", "timed_out", "interrupted"]),
                ))
                .with_required_child("ARTIFACT")
                .with_requires("ROUND_END")
                .with_max_count(1)
                .with_max_bytes(4096),
        )
        .with_tag(TagSpec::text("SUMMARY"))
}

fn check<T>(name: &str, json: &str, trongo: &str, want: &T)
where
    T: Serialize + DeserializeOwned + PartialEq + Debug,
{
    if std::env::var_os("COSMOS_BLESS_JSON").is_some() && name.ends_with("_events") {
        let path = format!("{}/tests/golden/{name}.json", env!("CARGO_MANIFEST_DIR"));
        std::fs::write(path, serde_json::to_string_pretty(want).unwrap() + "\n").unwrap();
        return;
    }
    let ir: T = serde_json::from_str(json).unwrap();
    assert_eq!(&ir, want, "{name}.json");
    let back: T = serde_json::from_str(&serde_json::to_string(&ir).unwrap()).unwrap();
    assert_eq!(&back, want);
    #[cfg(feature = "trongo")]
    {
        use cosmos_llm_adapter::trongo::{from_trongo, to_trongo};
        if std::env::var_os("COSMOS_BLESS").is_some() {
            let path = format!("{}/tests/golden/{name}.trongo", env!("CARGO_MANIFEST_DIR"));
            std::fs::write(path, to_trongo(want).unwrap() + "\n").unwrap();
        } else {
            let ir: T = from_trongo(trongo).unwrap();
            assert_eq!(&ir, want, "{name}.trongo");
            let back: T = from_trongo(&to_trongo(&ir).unwrap()).unwrap();
            assert_eq!(&back, want);
        }
    }
    #[cfg(not(feature = "trongo"))]
    let _ = trongo;
}

/// Feeds `input` split at `cuts` (sorted byte offsets), then finishes.
fn parse_split(
    grammar: &TaggedGrammar,
    input: &[u8],
    cuts: &[usize],
) -> Result<Vec<TaggedEvent>, TaggedParseError> {
    let mut parser = TaggedStreamParser::new(grammar.clone())?;
    let mut events = Vec::new();
    let mut from = 0;
    for &cut in cuts.iter().chain([input.len()].iter()) {
        events.extend(parser.feed(&input[from..cut])?);
        from = cut;
    }
    events.extend(parser.finish()?);
    Ok(events)
}

fn parse(grammar: &TaggedGrammar, input: &str) -> Result<Vec<TaggedEvent>, TaggedParseError> {
    parse_split(grammar, input.as_bytes(), &[])
}

/// A small deterministic generator, so split tests need no extra crate.
struct Lcg(u64);

impl Lcg {
    fn next(&mut self, bound: usize) -> usize {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        ((self.0 >> 33) as usize) % bound.max(1)
    }
}

/// Asserts that every single split point, one byte at a time, and many
/// random multi-way splits all give the same result as the whole input.
fn assert_split_independent(grammar: &TaggedGrammar, input: &[u8]) {
    let whole = parse_split(grammar, input, &[]);
    for cut in 0..=input.len() {
        assert_eq!(parse_split(grammar, input, &[cut]), whole, "split at {cut}");
    }
    let bytes: Vec<usize> = (1..input.len()).collect();
    assert_eq!(parse_split(grammar, input, &bytes), whole, "byte at a time");
    let mut rng = Lcg(input.len() as u64);
    for round in 0..200 {
        let mut cuts: Vec<usize> = (0..rng.next(40) + 1)
            .map(|_| rng.next(input.len() + 1))
            .collect();
        cuts.sort_unstable();
        assert_eq!(
            parse_split(grammar, input, &cuts),
            whole,
            "round {round}: {cuts:?}"
        );
    }
}

fn warnings(events: &[TaggedEvent]) -> Vec<(WarningKind, Option<&str>)> {
    events
        .iter()
        .filter_map(|e| match e {
            TaggedEvent::Warning(w) => Some((w.kind, w.tag.as_deref())),
            _ => None,
        })
        .collect()
}

fn body_of(events: &[TaggedEvent], n: usize) -> &str {
    events
        .iter()
        .filter_map(|e| match e {
            TaggedEvent::Body { body, .. } => Some(body.as_str()),
            _ => None,
        })
        .nth(n)
        .unwrap()
}

fn text_of<'a>(events: &'a [TaggedEvent], tag: &str) -> Vec<&'a str> {
    events
        .iter()
        .filter_map(|e| match e {
            TaggedEvent::Close {
                tag: t,
                text: Some(text),
                ..
            } if t == tag => Some(text.as_str()),
            _ => None,
        })
        .collect()
}

#[test]
fn critique_grammar_golden() {
    let grammar = critique();
    grammar.validate().unwrap();
    check(
        "critique_grammar",
        include_str!("golden/critique_grammar.json"),
        include_str!("golden/critique_grammar.trongo"),
        &grammar,
    );
}

#[test]
fn critique_events_golden() {
    let events = parse(&critique(), HAPPY).unwrap();
    check(
        "critique_events",
        include_str!("golden/critique_events.json"),
        include_str!("golden/critique_events.trongo"),
        &events,
    );
}

#[test]
fn the_fixture_parses_the_same_under_every_split() {
    assert_split_independent(&critique(), HAPPY.as_bytes());
}

#[test]
fn soft_problems_become_warnings() {
    let events = parse(&critique(), HAPPY).unwrap();
    assert_eq!(
        warnings(&events),
        [
            (WarningKind::ValueClamped, Some("DIM")),
            (WarningKind::UnknownValue, Some("PANELIST")),
            (WarningKind::UnknownTag, Some("VIBES")),
            (WarningKind::DuplicateTag, Some("SHIP")),
        ]
    );
}

#[test]
fn a_score_of_14_on_a_10_point_scale_is_clamped() {
    let events = parse(&critique(), HAPPY).unwrap();
    let i = events
        .iter()
        .position(|e| matches!(e, TaggedEvent::Warning(w) if w.kind == WarningKind::ValueClamped))
        .unwrap();
    let TaggedEvent::Warning(w) = &events[i] else {
        unreachable!()
    };
    assert_eq!(w.detail, "DIM.score = 14 was clamped to 10");
    let TaggedEvent::Open { tag, attrs, .. } = &events[i + 1] else {
        panic!("{:?}", events[i + 1]);
    };
    assert_eq!(tag, "DIM");
    assert_eq!(attrs["score"], json!(10));

    // The scale comes from the run, not a constant.
    let run = HAPPY.replace("scale=\"10\"", "scale=\"100\"");
    let events = parse(&critique(), &run).unwrap();
    assert!(!warnings(&events).contains(&(WarningKind::ValueClamped, Some("DIM"))));
}

#[test]
fn closing_tag_look_alikes_inside_cdata_do_not_close_the_artifact() {
    let events = parse(&critique(), HAPPY).unwrap();
    assert_eq!(
        body_of(&events, 1),
        "<script>const s = \"</ARTIFACT></SHIP><SUMMARY>hijack</SUMMARY>\";</script>"
    );
    assert_eq!(
        text_of(&events, "SUMMARY"),
        ["Moved the wordmark, fixed contrast."]
    );
    // Whitespace around a CDATA payload is layout, not content.
    assert!(body_of(&events, 0).starts_with("\n<!doctype html>\n<h1>The Future"));
    assert!(body_of(&events, 0).ends_with("Request Access</a>\n      "));
}

#[test]
fn text_bodies_keep_markup_and_unwrap_cdata() {
    let grammar = TaggedGrammar::new(["a"]).with_tag(TagSpec::text("a"));
    let events = parse(&grammar, "<a>x < y <b>z</b> </ab> <![CDATA[</a>]]>!</a>").unwrap();
    assert_eq!(text_of(&events, "a"), ["x < y <b>z</b> </ab> </a>!"]);
    let events = parse(
        &grammar,
        "<a>\n  <![CDATA[ one ]]>\n  <![CDATA[two]]>\n</a>",
    )
    .unwrap();
    assert_eq!(text_of(&events, "a"), [" one \n  two"]);
}

/// `n` copies of a four-byte emoji: `n` characters, `4n` bytes.
fn emoji(n: usize) -> String {
    "🚀".repeat(n)
}

#[test]
fn caps_count_utf8_bytes_not_characters() {
    let grammar = TaggedGrammar::new(["a"]).with_tag(TagSpec::raw("a").with_max_bytes(40));
    // `<a>` + `</a>` is 7 bytes; 8 emoji are 8 characters but 32 bytes.
    let fits = format!("<a>{}</a>", emoji(8));
    assert_eq!(fits.len(), 39);
    assert!(parse(&grammar, &fits).is_ok());
    // Nine emoji are still only 16 characters of block, but 43 bytes.
    let over = format!("<a>{}</a>", emoji(9));
    assert!(over.chars().count() < 40);
    assert_eq!(
        parse(&grammar, &over),
        Err(TaggedParseError::Oversize {
            tag: Some("a".into()),
            limit: 40,
            offset: 0,
        })
    );
    assert_split_independent(&grammar, over.as_bytes());
    assert_split_independent(&grammar, fits.as_bytes());
}

#[test]
fn an_unclosed_block_fails_while_it_is_still_buffering() {
    let grammar = critique();
    let mut parser = TaggedStreamParser::new(grammar).unwrap();
    parser
        .feed_str(r#"<CRITIQUE_RUN scale="10"><ROUND n="1"><PANELIST role="critic"><NOTES>"#)
        .unwrap();
    let mut result = Ok(Vec::new());
    for _ in 0..1000 {
        result = parser.feed_str("日本語");
        if result.is_err() {
            break;
        }
    }
    let err = result.unwrap_err();
    assert_eq!(
        err,
        TaggedParseError::Oversize {
            tag: Some("PANELIST".into()),
            limit: 4096,
            offset: 38,
        }
    );
    // The parser stays failed.
    assert_eq!(parser.feed_str("</NOTES>"), Err(err.clone()));
    assert_eq!(parser.finish(), Err(err));
}

#[test]
fn a_runaway_tag_token_is_capped() {
    let long = format!(
        r#"<CRITIQUE_RUN scale="10"><ROUND n="1" note="{}">"#,
        "x".repeat(600)
    );
    let err = parse(&critique(), &long).unwrap_err();
    assert_eq!(
        err,
        TaggedParseError::Oversize {
            tag: None,
            limit: 512,
            offset: 25,
        }
    );
    // Outside every tag, an overlong `<…` is prose, not an error.
    let prose = format!("<{} {}", "y".repeat(600), HAPPY);
    assert!(parse(&critique(), &prose).is_ok());
    assert_split_independent(&critique(), prose.as_bytes());
    assert_split_independent(&critique(), long.as_bytes());
}

/// Wraps rounds in a run envelope.
fn run(inner: &str) -> String {
    format!(r#"<CRITIQUE_RUN scale="10">{inner}</CRITIQUE_RUN>"#)
}

const ROUND: &str = r#"<ROUND n="1"><ROUND_END n="1" decision="ship"></ROUND_END></ROUND>"#;

#[test]
fn envelope_and_structure_errors_are_fatal() {
    let grammar = critique();
    let cases = [
        (
            r#"Plan: <ROUND n="1"></ROUND>"#.to_owned(),
            "malformed reply at byte 6: <ROUND> appeared outside <CRITIQUE_RUN>",
        ),
        (
            run(r#"<SHIP><ARTIFACT mime="x">y</ARTIFACT></SHIP>"#),
            "malformed reply at byte 25: <SHIP> appeared before any </ROUND_END>",
        ),
        (
            run(r#"<ROUND n="1"><PANELIST role="critic"></ROUND>"#),
            "malformed reply at byte 62: </ROUND> does not close <PANELIST>",
        ),
        (
            run(r#"<ROUND n="1"><NOTES>x</NOTES></ROUND>"#),
            "malformed reply at byte 38: <NOTES> is not allowed inside <ROUND>",
        ),
        (
            run(&format!("{ROUND}<SHIP><SUMMARY>s</SUMMARY></SHIP>")),
            "<SHIP> has no <ARTIFACT>",
        ),
        (
            run(&format!(
                "{ROUND}<SHIP><ARTIFACT mime=\"x\"> <![CDATA[ ]]> </ARTIFACT></SHIP>"
            )),
            "<ARTIFACT> at byte 97 is empty",
        ),
        (
            run(r#"<ROUND n="1" <PANELIST>"#),
            "malformed reply at byte 25: a tag has junk where an attribute or '>' belongs",
        ),
        (
            run(r#"<ROUND n="1"><PANELIST role="copy"><NOTES>x"#),
            "malformed reply at byte 60: <NOTES> was never closed",
        ),
        (
            r#"<CRITIQUE_RUN scale="10"><ROUND n="1"><PANELIST role="copy"><NOTES><![CDATA[x"#
                .to_owned(),
            "malformed reply at byte 67: the reply ended inside a CDATA section",
        ),
        (
            r#"<CRITIQUE_RUN scale="10"></CRITIQUE_R"#.to_owned(),
            "malformed reply at byte 25: the reply ended inside a tag",
        ),
        (
            "No run at all.".to_owned(),
            "the reply has no <CRITIQUE_RUN>",
        ),
    ];
    for (input, message) in &cases {
        let err = parse(&grammar, input).unwrap_err();
        assert_eq!(err.to_string(), *message, "{input}");
        assert_split_independent(&grammar, input.as_bytes());
    }
}

#[test]
fn invalid_utf8_in_a_body_is_malformed() {
    let grammar = TaggedGrammar::new(["a"]).with_tag(TagSpec::text("a"));
    let err = parse_split(&grammar, b"<a>\xff</a>", &[]).unwrap_err();
    assert_eq!(
        err.to_string(),
        "malformed reply at byte 0: <a> holds invalid UTF-8"
    );
}

#[test]
fn a_missing_outer_close_is_soft_unless_strict() {
    let grammar = critique();
    let input = HAPPY.replace("</CRITIQUE_RUN>", "");
    let events = parse(&grammar, &input).unwrap();
    assert_eq!(
        warnings(&events).last(),
        Some(&(WarningKind::UnclosedTag, Some("CRITIQUE_RUN")))
    );
    assert!(matches!(
        events.last(),
        Some(TaggedEvent::Close { tag, .. }) if tag == "CRITIQUE_RUN"
    ));
    assert_split_independent(&grammar, input.as_bytes());
}

#[test]
fn strict_mode_turns_the_first_warning_into_an_error() {
    let mut parser = TaggedStreamParser::new(critique()).unwrap().strict();
    let err = parser.feed_str(HAPPY).unwrap_err();
    let TaggedParseError::Strict { warning } = &err else {
        panic!("{err:?}");
    };
    let ParserWarning {
        kind,
        tag,
        detail,
        offset,
        ..
    } = warning;
    assert_eq!(*kind, WarningKind::ValueClamped);
    assert_eq!(tag.as_deref(), Some("DIM"));
    assert_eq!(detail, "DIM.score = 14 was clamped to 10");
    let at = HAPPY.find(r#"<DIM name="contrast" score="14">"#).unwrap();
    assert_eq!(*offset, at as u64);
    assert!(err.to_string().starts_with("strict mode: DIM.score = 14"));
}

#[test]
fn stray_text_warns_once_per_run_of_text() {
    let grammar = TaggedGrammar::new(["a"])
        .with_tag(TagSpec::children("a", ["b"]))
        .with_tag(TagSpec::text("b"));
    let input = "<a> one <![CDATA[two]]> three <b/> four <b></b></a>";
    let events = parse(&grammar, input).unwrap();
    let offsets: Vec<u64> = events
        .iter()
        .filter_map(|e| match e {
            TaggedEvent::Warning(w) => Some(w.offset),
            _ => None,
        })
        .collect();
    assert_eq!(offsets, [4, 35]);
    assert_split_independent(&grammar, input.as_bytes());
}

#[test]
fn attributes_are_typed_and_checked() {
    let grammar = TaggedGrammar::new(["t"]).with_tag(
        TagSpec::text("t")
            .with_attr(AttrSpec::new("n", AttrType::integer(Some(1), Some(3))))
            .with_attr(AttrSpec::new("f", AttrType::Boolean))
            .with_attr(AttrSpec::new("x", AttrType::number(None, None)))
            .with_attr(AttrSpec::new("need", AttrType::String).required()),
    );
    let events = parse(
        &grammar,
        r#"<t n="9" f='true' x="NaN" extra="kept">body</t>"#,
    )
    .unwrap();
    assert_eq!(
        warnings(&events).iter().map(|w| w.0).collect::<Vec<_>>(),
        [
            WarningKind::ValueClamped,
            WarningKind::InvalidAttr,
            WarningKind::MissingAttr
        ]
    );
    let TaggedEvent::Open { attrs, .. } = &events[3] else {
        panic!("{:?}", events[3]);
    };
    assert_eq!(
        serde_json::Value::Object(attrs.clone()),
        json!({ "n": 3, "f": true, "extra": "kept" })
    );
}

#[test]
fn an_invalid_grammar_is_rejected_up_front() {
    let err = TaggedStreamParser::new(TaggedGrammar::new(["nope"])).unwrap_err();
    assert_eq!(
        err.to_string(),
        "invalid grammar: top-level tag 'nope' is not declared"
    );
}
