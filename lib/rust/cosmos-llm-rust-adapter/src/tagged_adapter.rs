use serde_json::{Map, Value};

use cosmos_llm_registry::meta;
use cosmos_llm_signature::Signature;

use crate::adapter::{output_values, render_value, Adapter, AdapterPlugin};
use crate::error::AdapterError;
use crate::tagged::{TagSpec, TaggedEvent, TaggedGrammar, TaggedStreamParser};

/// Lays each field out inside its own `<name>…</name>` tag.
///
/// An alternative to JSON for long free-text fields, which models escape
/// badly inside JSON strings. A value holding its own close tag goes in a
/// `<![CDATA[…]]>` section, which [`TaggedAdapter::render_field`] adds when
/// needed. Replies are read with [`TaggedStreamParser`], so text around the
/// tags is ignored.
///
/// # Examples
///
/// ```
/// use cosmos_llm_adapter::{Adapter, TaggedAdapter};
/// use cosmos_llm_signature::Signature;
/// use serde_json::json;
///
/// let sig = Signature::parse("question -> code, lines: int").unwrap();
/// let reply = "Here you go.\n<code>\nif a < b { \"</code>\" }\n</code>\n<lines>1</lines>";
/// // An unwrapped "</code>" ends the field early, leaving a stray close tag...
/// assert!(TaggedAdapter::new().parse(&sig, reply).is_err());
/// let reply = "<code><![CDATA[if a < b { \"</code>\" }]]></code>\n<lines>1</lines>";
/// let out = TaggedAdapter::new().parse(&sig, reply).unwrap();
/// // ...and CDATA keeps it whole.
/// assert_eq!(out["code"], json!("if a < b { \"</code>\" }"));
/// assert_eq!(out["lines"], json!(1));
/// ```
#[derive(Debug, Clone, Copy, Default)]
pub struct TaggedAdapter {
    max_field_bytes: Option<u64>,
}

impl TaggedAdapter {
    /// An adapter with no size cap on fields.
    pub fn new() -> Self {
        Self::default()
    }

    /// Caps each output field at `bytes` UTF-8 bytes, tags included.
    #[must_use]
    pub fn with_max_field_bytes(mut self, bytes: u64) -> Self {
        self.max_field_bytes = Some(bytes);
        self
    }

    /// The grammar replies to `sig` are parsed with: one top-level text tag
    /// per output field.
    pub fn grammar(&self, sig: &Signature) -> TaggedGrammar {
        let names: Vec<&str> = sig.output_fields().map(|f| f.name.as_str()).collect();
        let mut grammar = TaggedGrammar::new(names.iter().copied());
        for name in names {
            let mut tag = TagSpec::text(name);
            if let Some(bytes) = self.max_field_bytes {
                tag = tag.with_max_bytes(bytes);
            }
            grammar = grammar.with_tag(tag);
        }
        grammar
    }

    /// Renders one field as a tag, using CDATA when the value would
    /// otherwise end its own tag early.
    ///
    /// ```
    /// use cosmos_llm_adapter::TaggedAdapter;
    ///
    /// assert_eq!(TaggedAdapter::render_field("a", "x < y"), "<a>\nx < y\n</a>");
    /// assert_eq!(
    ///     TaggedAdapter::render_field("a", "</a> ]]>"),
    ///     "<a><![CDATA[</a> ]]]]><![CDATA[>]]></a>"
    /// );
    /// ```
    pub fn render_field(name: &str, text: &str) -> String {
        let close = format!("</{name}");
        if text.contains(&close) || text.contains("<![CDATA[") {
            let escaped = text.replace("]]>", "]]]]><![CDATA[>");
            format!("<{name}><![CDATA[{escaped}]]></{name}>")
        } else {
            format!("<{name}>\n{text}\n</{name}>")
        }
    }
}

fn render_fields<'a>(fields: impl Iterator<Item = (&'a String, &'a Value)>) -> String {
    fields
        .map(|(name, value)| TaggedAdapter::render_field(name, &render_value(value)))
        .collect::<Vec<_>>()
        .join("\n\n")
}

impl Adapter for TaggedAdapter {
    fn format_instructions(&self, sig: &Signature) -> Result<String, AdapterError> {
        let mut lines = vec![
            "Respond with each output field inside its own tag, in this exact structure:"
                .to_owned(),
            String::new(),
        ];
        for field in sig.output_fields() {
            lines.push(format!("<{}>", field.name));
            lines.push(format!("{{{}, {}}}", field.name, field.type_hint()?));
            lines.push(format!("</{}>", field.name));
            lines.push(String::new());
        }
        lines.push(
            "Write values as plain text, without escaping. If a value contains its own \
             closing tag, wrap the value in <![CDATA[ ... ]]>."
                .to_owned(),
        );
        Ok(lines.join("\n"))
    }

    fn render_inputs(
        &self,
        sig: &Signature,
        inputs: &Map<String, Value>,
    ) -> Result<String, AdapterError> {
        Ok(render_fields(
            sig.input_fields()
                .filter_map(|field| inputs.get_key_value(&field.name)),
        ))
    }

    fn render_demo_outputs(
        &self,
        sig: &Signature,
        demo: &Map<String, Value>,
    ) -> Result<String, AdapterError> {
        Ok(render_fields(output_values(sig, demo).iter()))
    }

    fn extract(
        &self,
        sig: &Signature,
        completion: &str,
    ) -> Result<Map<String, Value>, AdapterError> {
        let events = TaggedStreamParser::parse_str(self.grammar(sig), completion)
            .map_err(|e| AdapterError::parse(e.to_string(), completion))?;
        let mut out = Map::new();
        for event in events {
            if let TaggedEvent::Close {
                tag,
                text: Some(text),
                ..
            } = event
            {
                out.insert(tag, Value::String(text.trim().to_owned()));
            }
        }
        if out.is_empty() {
            let first = sig
                .output_fields()
                .next()
                .map_or("field", |field| field.name.as_str());
            return Err(AdapterError::parse(
                format!("Expected field tags like <{first}>...</{first}> but found none in the response."),
                completion,
            ));
        }
        Ok(out)
    }
}

fn build() -> Box<dyn Adapter> {
    Box::new(TaggedAdapter::new())
}

cosmos_llm_registry::inventory::submit! {
    AdapterPlugin {
        meta: meta!("tagged").builtin().summary("Each field inside its own <name> tag"),
        build,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sig() -> Signature {
        Signature::parse("question, context -> answer, score: number").unwrap()
    }

    fn map(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    #[test]
    fn format_instructions_show_every_output_tag() {
        let text = TaggedAdapter::new().format_instructions(&sig()).unwrap();
        assert!(
            text.contains("<answer>\n{answer, a string}\n</answer>"),
            "{text}"
        );
        assert!(
            text.contains("<score>\n{score, a number}\n</score>"),
            "{text}"
        );
    }

    #[test]
    fn inputs_render_in_field_order_and_skip_absent_fields() {
        let text = TaggedAdapter::new()
            .render_inputs(
                &sig(),
                &map(json!({ "context": ["a", "b"], "question": "Why?" })),
            )
            .unwrap();
        assert_eq!(
            text,
            "<question>\nWhy?\n</question>\n\n<context>\n[\"a\",\"b\"]\n</context>"
        );
    }

    #[test]
    fn parse_reads_tags_ignores_prose_and_keeps_the_last_copy() {
        let reply = "Sure! <b>bold</b>\n<answer>first</answer>\n<answer>\nFour,\nas in 4.\n</answer>\n<score> 0.9 </score>\n<extra>x</extra>";
        let out = TaggedAdapter::new().parse(&sig(), reply).unwrap();
        assert_eq!(
            Value::Object(out),
            json!({ "answer": "Four,\nas in 4.", "score": 0.9 })
        );
    }

    #[test]
    fn a_reply_without_tags_is_a_parse_error_carrying_the_reply() {
        let err = TaggedAdapter::new()
            .parse(&sig(), "The answer is 4.")
            .unwrap_err();
        assert_eq!(
            err,
            AdapterError::parse(
                "Expected field tags like <answer>...</answer> but found none in the response.",
                "The answer is 4."
            )
        );
    }

    #[test]
    fn an_unclosed_field_and_an_oversize_field_are_parse_errors() {
        let err = TaggedAdapter::new()
            .parse(&sig(), "<answer>cut off")
            .unwrap_err();
        assert_eq!(
            err.to_string(),
            "malformed reply at byte 0: <answer> was never closed"
        );
        let err = TaggedAdapter::new()
            .with_max_field_bytes(20)
            .parse(&sig(), "<answer>ééééééé</answer>")
            .unwrap_err();
        assert_eq!(err.to_string(), "<answer> block at byte 0 exceeds 20 bytes");
    }

    #[test]
    fn demo_outputs_round_trip_through_parse_even_with_markup() {
        let adapter = TaggedAdapter::new();
        for answer in ["line one\nline two", "use </answer> ]]> <![CDATA[ here"] {
            let demo = map(json!({ "answer": answer, "score": 0.5 }));
            let text = adapter.render_demo_outputs(&sig(), &demo).unwrap();
            assert_eq!(adapter.parse(&sig(), &text).unwrap(), demo, "{text}");
        }
    }

    #[test]
    fn registered_as_tagged() {
        assert!(crate::adapter("tagged").is_ok());
    }
}
