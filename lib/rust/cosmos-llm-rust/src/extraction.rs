//! Typed-field extraction: the request and result types for extraction
//! models such as Cloudflare's Clairic.
//!
//! An extraction model is not a chat model. It reads a text `state` (or
//! images, or PDFs) and returns one typed value per requested field, or
//! `null` when the input does not determine it. There are no messages and no
//! generated prose.
//!
//! [`ExtractionRequest`] is what a caller builds; [`Extraction`] is what
//! [`Client::extract`](crate::Client::extract) returns. Both are plain serde
//! and mirror the Ruby `Cosmos::Llm::Extraction`.
//!
//! # Examples
//!
//! ```
//! use cosmos_llm::extraction::{ExtractionRequest, FieldSpec, FieldType};
//! use serde_json::json;
//!
//! let req = ExtractionRequest::new("Acme invoice. Total due: $1,234.50 by March 3.")
//!     .field("total", FieldSpec::new(FieldType::Number).with("decimals", json!(2)))
//!     .field("due", FieldSpec::new(FieldType::Date))
//!     .with_reference_date("2026-01-01");
//!
//! let wire = req.to_wire();
//! assert_eq!(wire["model"], "clairic");
//! assert_eq!(wire["fields"]["total"], json!({"type": "number", "decimals": 2}));
//! ```

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::error::CosmosError;
use crate::types::{InputAccounting, Usage, UsageSource};

/// The extraction model a request uses when none is set.
pub const DEFAULT_EXTRACTION_MODEL: &str = "clairic";

/// A field's type. Each takes its own options ([`FieldSpec::options`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[non_exhaustive]
pub enum FieldType {
    /// A span of the input, or free text with `knowledge: true`.
    Text,
    /// A number; takes `unit`, `integer`, `decimals`, `minimum`, `maximum`.
    Number,
    /// A number computed from the input rather than read from it.
    Compute,
    /// An ISO date.
    Date,
    /// A time of day.
    Time,
    /// An ISO date and time.
    Datetime,
    /// A length of time; takes `unit` (`seconds` .. `years`).
    Duration,
    /// True or false.
    Boolean,
    /// One of the values listed in `enum`.
    Enum,
    /// An object with the `properties` given.
    Object,
    /// A list of `items` (`text`, `number`, `date`, or an object spec).
    List,
    /// A distribution between `min` and `max`.
    Estimate,
    /// A series of estimates, `horizon` steps of `interval`.
    Forecast,
}

/// One field to extract: its type and that type's options.
///
/// Options are sent as given (`instructions`, `nullable`, `unit`,
/// `decimals`, `enum`, `items`, `min`/`max`, ...). The provider rejects
/// keys a type does not take.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FieldSpec {
    /// The field's type.
    #[serde(rename = "type")]
    pub kind: FieldType,
    /// The type's options, as wire JSON.
    #[serde(flatten)]
    pub options: Map<String, Value>,
}

impl FieldSpec {
    /// A field of type `kind` with no options.
    pub fn new(kind: FieldType) -> Self {
        Self {
            kind,
            options: Map::new(),
        }
    }

    /// Sets one option (builder pattern).
    #[must_use]
    pub fn with(mut self, key: impl Into<String>, value: Value) -> Self {
        self.options.insert(key.into(), value);
        self
    }

    /// Sets `instructions`: what the field should contain.
    #[must_use]
    pub fn instructions(self, text: impl Into<String>) -> Self {
        self.with("instructions", Value::String(text.into()))
    }
}

/// An extraction request.
///
/// At least one field is required, and a `state`, an image or a document.
/// [`ExtractionRequest::validate`] checks both before anything is sent.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ExtractionRequest {
    /// `clairic` or a full `@cf/...` id.
    pub model: String,
    /// The text to read.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state: Option<String>,
    /// Field name => spec.
    pub fields: BTreeMap<String, FieldSpec>,
    /// Data URLs, or `{"content_type", "base64"}` objects.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<Value>,
    /// PDFs, as for `images`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub documents: Vec<Value>,
    /// Anchors dates written without a year.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reference_date: Option<String>,
    /// `include_quantiles`, `return_state_text`.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub options: Map<String, Value>,
    /// Other top-level body keys, written last.
    #[serde(default, skip_serializing_if = "Map::is_empty")]
    pub extra: Map<String, Value>,
}

impl ExtractionRequest {
    /// A request to read `state` with the default model and no fields yet.
    pub fn new(state: impl Into<String>) -> Self {
        Self {
            state: Some(state.into()),
            ..Self::empty()
        }
    }

    /// A request with no state, for images or documents only.
    pub fn empty() -> Self {
        Self {
            model: DEFAULT_EXTRACTION_MODEL.to_owned(),
            state: None,
            fields: BTreeMap::new(),
            images: Vec::new(),
            documents: Vec::new(),
            reference_date: None,
            options: Map::new(),
            extra: Map::new(),
        }
    }

    /// Adds a field (builder pattern).
    #[must_use]
    pub fn field(mut self, name: impl Into<String>, spec: FieldSpec) -> Self {
        self.fields.insert(name.into(), spec);
        self
    }

    /// Sets the model (builder pattern).
    #[must_use]
    pub fn with_model(mut self, model: impl Into<String>) -> Self {
        self.model = model.into();
        self
    }

    /// Adds an image: a data URL or a `{"content_type", "base64"}` object.
    #[must_use]
    pub fn with_image(mut self, image: impl Into<Value>) -> Self {
        self.images.push(image.into());
        self
    }

    /// Adds a PDF, as for [`ExtractionRequest::with_image`].
    #[must_use]
    pub fn with_document(mut self, document: impl Into<Value>) -> Self {
        self.documents.push(document.into());
        self
    }

    /// Sets the reference date (an ISO date).
    #[must_use]
    pub fn with_reference_date(mut self, date: impl Into<String>) -> Self {
        self.reference_date = Some(date.into());
        self
    }

    /// Sets one entry of `options`.
    #[must_use]
    pub fn with_option(mut self, key: impl Into<String>, value: Value) -> Self {
        self.options.insert(key.into(), value);
        self
    }

    /// Checks there is at least one field and something to read.
    ///
    /// # Errors
    ///
    /// [`CosmosError::InvalidRequest`], attributed to `provider`.
    pub fn validate(&self, provider: &str) -> Result<(), CosmosError> {
        let invalid = |message: &str, param: &str| CosmosError::InvalidRequest {
            provider: provider.to_owned(),
            message: message.to_owned(),
            param: Some(param.to_owned()),
        };
        if self.fields.is_empty() {
            return Err(invalid("an extraction needs at least one field", "fields"));
        }
        let no_state = self.state.as_deref().map_or(true, str::is_empty);
        if no_state && self.images.is_empty() && self.documents.is_empty() {
            return Err(invalid(
                "an extraction needs a state, an image or a document",
                "state",
            ));
        }
        Ok(())
    }

    /// The request body: the fields above, `extra` written last.
    pub fn to_wire(&self) -> Value {
        let mut body = json!(self);
        if let Some(obj) = body.as_object_mut() {
            obj.remove("extra");
            for (key, value) in &self.extra {
                obj.insert(key.clone(), value.clone());
            }
        }
        body
    }
}

/// One field's answer.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ExtractionAnswer {
    /// The answer's type, as the provider names it.
    #[serde(rename = "type", default)]
    pub kind: String,
    /// The typed value; `null` when the input does not determine it.
    /// Estimates and forecasts carry their distribution in
    /// [`ExtractionAnswer::rest`] (`median`, `p10`, `p90`, `steps`, ...).
    #[serde(default)]
    pub value: Value,
    /// The best non-null candidate, for the types that return one (date,
    /// time, datetime, duration, compute), even when `value` is `null`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guess: Option<Value>,
    /// The model's probability for the returned value (for the guess, on
    /// typed answers).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confidence: Option<f64>,
    /// `[start, end]` character offsets into the state.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub span: Option<[u64; 2]>,
    /// Everything else the provider sent for this answer.
    #[serde(flatten)]
    pub rest: Map<String, Value>,
}

impl ExtractionAnswer {
    /// Whether the input determined a value.
    pub fn is_present(&self) -> bool {
        !self.value.is_null()
    }
}

/// The result of an extraction request: one [`ExtractionAnswer`] per field.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[non_exhaustive]
pub struct Extraction {
    /// Field name => answer.
    pub answers: BTreeMap<String, ExtractionAnswer>,
    /// The model that answered, as the response names it (`clairic-27b`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The provider name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    /// `prompt_tokens` counts every input token across the model's passes,
    /// which is what Cloudflare bills.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<Usage>,
    /// True when any answer is invalid or incomplete.
    #[serde(default)]
    pub truncated: bool,
    /// The text spans index into, when asked for with `return_state_text`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state_text: Option<String>,
}

impl Extraction {
    /// Reads a provider response body, unwrapping Cloudflare's `result`
    /// envelope when there is one.
    ///
    /// # Errors
    ///
    /// [`CosmosError::InvalidResponse`] when the body has no `answers`
    /// object or an answer does not parse.
    pub fn from_wire(provider: &str, model: &str, body: &Value) -> Result<Self, CosmosError> {
        let body = if body["result"].is_object() {
            &body["result"]
        } else {
            body
        };
        let invalid = |message: String| CosmosError::InvalidResponse {
            provider: provider.to_owned(),
            message,
        };
        let answers = body["answers"]
            .as_object()
            .ok_or_else(|| invalid("extraction response has no answers".to_owned()))?
            .iter()
            .map(|(name, answer)| {
                serde_json::from_value(answer.clone())
                    .map(|a| (name.clone(), a))
                    .map_err(|e| invalid(format!("answer {name}: {e}")))
            })
            .collect::<Result<_, _>>()?;
        let usage = body["usage"].as_object().map(|raw| {
            let count = |key: &str| {
                raw.get(key)
                    .and_then(Value::as_u64)
                    .map_or(0, |n| u32::try_from(n).unwrap_or(u32::MAX))
            };
            let mut usage = Usage::from_tokens(count("input_tokens"), count("output_tokens"));
            usage.accounting = Some(InputAccounting::Inclusive);
            usage.source = Some(UsageSource::Provider);
            usage.cost_status = Some(usage.effective_cost_status());
            usage
        });
        Ok(Self {
            answers,
            model: Some(body["model"].as_str().unwrap_or(model).to_owned()),
            provider: Some(provider.to_owned()),
            usage,
            truncated: body["truncated"].as_bool().unwrap_or(false),
            state_text: body["state_text"].as_str().map(str::to_owned),
        })
    }

    /// The field's value; `None` when it is `null` or was not asked for.
    pub fn get(&self, name: &str) -> Option<&Value> {
        self.answers
            .get(name)
            .map(|a| &a.value)
            .filter(|v| !v.is_null())
    }

    /// The field's full answer.
    pub fn answer(&self, name: &str) -> Option<&ExtractionAnswer> {
        self.answers.get(name)
    }

    /// Every field's value, `null` included.
    pub fn values(&self) -> BTreeMap<String, Value> {
        self.answers
            .iter()
            .map(|(name, a)| (name.clone(), a.value.clone()))
            .collect()
    }

    /// Input tokens billed, when reported.
    pub fn tokens(&self) -> Option<u32> {
        self.usage.as_ref().map(|u| u.prompt_tokens)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn body() -> Value {
        json!({
            "model": "clairic-27b",
            "answers": {
                "total": {"type": "number", "value": 1234.5, "confidence": 0.97, "span": [27, 36]},
                "due": {"type": "date", "value": null, "guess": "2026-03-03", "p_null": 0.6}
            },
            "truncated": false,
            "usage": {"input_tokens": 120, "output_tokens": 9, "passes": 2}
        })
    }

    #[test]
    fn to_wire_writes_type_and_options_and_skips_empty_keys() {
        let mut req = ExtractionRequest::new("x").field(
            "a",
            FieldSpec::new(FieldType::Datetime).instructions("when"),
        );
        req.extra
            .insert("model".into(), json!("@cf/cloudflare/clairic"));
        let wire = req.to_wire();
        assert_eq!(
            wire,
            json!({
                "model": "@cf/cloudflare/clairic",
                "state": "x",
                "fields": {"a": {"type": "datetime", "instructions": "when"}}
            })
        );
    }

    #[test]
    fn validate_needs_a_field_and_something_to_read() {
        let no_fields = ExtractionRequest::new("x")
            .validate("cloudflare")
            .unwrap_err();
        assert!(matches!(no_fields, CosmosError::InvalidRequest { .. }));

        let spec = FieldSpec::new(FieldType::Text);
        assert!(ExtractionRequest::empty()
            .field("a", spec.clone())
            .validate("cloudflare")
            .is_err());
        assert!(ExtractionRequest::empty()
            .field("a", spec)
            .with_image("data:image/png;base64,AAAA")
            .validate("cloudflare")
            .is_ok());
    }

    #[test]
    fn from_wire_reads_answers_usage_and_rest() {
        let x = Extraction::from_wire("cloudflare", "clairic", &body()).unwrap();
        assert_eq!(x.model.as_deref(), Some("clairic-27b"));
        assert_eq!(x.get("total"), Some(&json!(1234.5)));
        assert_eq!(x.get("due"), None);
        let due = x.answer("due").unwrap();
        assert_eq!(due.guess, Some(json!("2026-03-03")));
        assert_eq!(due.rest["p_null"], json!(0.6));
        assert_eq!(x.answer("total").unwrap().span, Some([27, 36]));
        assert_eq!(x.tokens(), Some(120));
        assert_eq!(x.usage.as_ref().unwrap().completion_tokens, 9);
        assert!(!x.truncated);
    }

    #[test]
    fn from_wire_unwraps_the_cloudflare_envelope() {
        let wrapped = json!({"result": body(), "success": true, "errors": [], "messages": []});
        let x = Extraction::from_wire("cloudflare", "clairic", &wrapped).unwrap();
        assert_eq!(x.get("total"), Some(&json!(1234.5)));
    }

    #[test]
    fn from_wire_without_answers_is_an_invalid_response() {
        let err = Extraction::from_wire("cloudflare", "clairic", &json!({})).unwrap_err();
        assert!(matches!(err, CosmosError::InvalidResponse { .. }));
    }

    #[test]
    fn round_trips_through_serde() {
        let x = Extraction::from_wire("cloudflare", "clairic", &body()).unwrap();
        let back: Extraction = serde_json::from_value(json!(x)).unwrap();
        assert_eq!(back, x);
    }
}
