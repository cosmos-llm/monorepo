//! The network-free half of a Langfuse exporter: the ingestion payload, how
//! to read the response, and when to retry.
//!
//! No HTTP client is bundled. [`LangfuseExporter`] sends through an
//! [`HttpTransport`] the host provides (a few lines over `reqwest` or `ureq`,
//! with the project's keys as basic auth), which keeps this crate free of a
//! network stack and lets every rule here be tested offline.
//!
//! Delivery rules, from open-design's `langfuse-trace.ts`:
//!
//! - Retry only on 429 and 5xx. Any other failure status drops the batch.
//! - A 207 is a success at the HTTP level but may carry per-event errors;
//!   each listed id is dropped and the rest are delivered.
//! - A transport error (no response) drops the batch; it is not retried
//!   here, because whether the request reached the server is unknown. Ids
//!   are stable, so the host may safely re-export later.
//!
//! The mapping (`event-create` per trace event, `score-create` per feedback
//! score) is a starting point; check it against a Langfuse project before
//! relying on it, ideally in [`ShadowMode::Dual`](super::ShadowMode::Dual).

use serde_json::{json, Map, Value};

use super::{in_order, Delivery, DeliveryState, DropReason, ExportBatch, Exporter, TraceEvent};

/// The ingestion endpoint, relative to the Langfuse host.
pub const INGESTION_PATH: &str = "/api/public/ingestion";

/// A response from the transport.
#[derive(Debug, Clone, PartialEq)]
pub struct HttpResponse {
    /// The status code.
    pub status: u16,
    /// The body, parsed as JSON (`Null` when empty or not JSON).
    pub body: Value,
}

/// Sends one JSON POST. Implemented by the host.
pub trait HttpTransport: Send {
    /// POSTs `body` to `path`.
    ///
    /// # Errors
    ///
    /// When no response arrived.
    fn post_json(&mut self, path: &str, body: &Value) -> Result<HttpResponse, String>;
}

/// Whether a status is worth another attempt: 429 or 5xx.
pub fn is_retryable(status: u16) -> bool {
    status == 429 || (500..=599).contains(&status)
}

/// Unix milliseconds as an RFC 3339 UTC timestamp.
fn iso8601(ms: u64) -> String {
    let secs = ms / 1000;
    let days = i64::try_from(secs / 86_400).unwrap_or(0);
    let rem = secs % 86_400;
    // Howard Hinnant's civil_from_days.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{:03}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60,
        ms % 1000
    )
}

fn item(event: &TraceEvent) -> Value {
    let mut item = Map::new();
    item.insert("id".into(), json!(event.id));
    if let Some(ms) = event.timestamp_ms {
        item.insert("timestamp".into(), json!(iso8601(ms)));
    }
    if event.event_type == "score" {
        item.insert("type".into(), json!("score-create"));
        let mut body = json!({
            "id": event.id,
            "traceId": event.run_id,
            "name": event.body.get("name").cloned().unwrap_or(json!("user_rating")),
            "value": event.body.get("value").cloned().unwrap_or(Value::Null),
        });
        if let Some(reason) = event.body.get("reason").filter(|r| !r.is_null()) {
            body["comment"] = reason.clone();
        }
        item.insert("body".into(), body);
    } else {
        item.insert("type".into(), json!("event-create"));
        item.insert(
            "body".into(),
            json!({
                "id": event.id,
                "traceId": event.run_id,
                "name": event.event_type,
                "input": event.body,
                "metadata": {
                    "kind": event.kind,
                    "observationId": event.observation_id,
                    "seq": event.seq,
                },
            }),
        );
    }
    Value::Object(item)
}

/// The ingestion request body for `batch`.
pub fn ingestion_body(batch: &ExportBatch) -> Value {
    json!({"batch": batch.events().iter().map(item).collect::<Vec<_>>()})
}

/// What one attempt's response means.
#[derive(Debug, Clone, PartialEq)]
pub enum Attempt {
    /// Settled: one delivery per event.
    Done(Vec<Delivery>),
    /// A retryable status; try again.
    Retry(u16),
}

/// Reads one ingestion response for `batch`.
///
/// # Examples
///
/// ```
/// use cosmos_llm_observe::export::langfuse::{interpret, Attempt};
/// use cosmos_llm_observe::{Feedback, Redactor};
/// use serde_json::json;
///
/// let batch = Feedback::thumbs("r", true, None).to_batch(&Redactor::builtin());
/// assert_eq!(interpret(503, &json!(null), &batch), Attempt::Retry(503));
/// ```
pub fn interpret(status: u16, body: &Value, batch: &ExportBatch) -> Attempt {
    let all = |f: &dyn Fn(String) -> Delivery| batch.ids().into_iter().map(f).collect();
    if is_retryable(status) {
        return Attempt::Retry(status);
    }
    if status == 207 {
        let errors: Vec<(String, Option<u16>, String)> = body
            .get("errors")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|e| {
                let id = e.get("id")?.as_str()?.to_owned();
                let status = e
                    .get("status")
                    .and_then(Value::as_u64)
                    .and_then(|s| u16::try_from(s).ok());
                let message = e
                    .get("message")
                    .or_else(|| e.get("error"))
                    .map(|m| m.as_str().map_or_else(|| m.to_string(), str::to_owned))
                    .unwrap_or_default();
                Some((id, status, message))
            })
            .collect();
        return Attempt::Done(all(
            &|id| match errors.iter().find(|(eid, ..)| *eid == id) {
                Some((_, status, message)) => Delivery::Dropped {
                    id,
                    reason: DropReason::Rejected {
                        status: *status,
                        message: message.clone(),
                    },
                },
                None => Delivery::Delivered { id },
            },
        ));
    }
    if (200..300).contains(&status) {
        return Attempt::Done(all(&|id| Delivery::Delivered { id }));
    }
    let message = body
        .get("message")
        .and_then(Value::as_str)
        .map_or_else(|| body.to_string(), str::to_owned);
    Attempt::Done(all(&|id| Delivery::Dropped {
        id,
        reason: DropReason::Rejected {
            status: Some(status),
            message: message.clone(),
        },
    }))
}

/// Sends batches to Langfuse's ingestion API through a host transport.
#[derive(Debug)]
pub struct LangfuseExporter<T: HttpTransport> {
    transport: T,
    max_attempts: u32,
    state: DeliveryState,
}

impl<T: HttpTransport> LangfuseExporter<T> {
    /// Sends through `transport`, with up to three attempts per batch.
    pub fn new(transport: T) -> Self {
        Self {
            transport,
            max_attempts: 3,
            state: DeliveryState::new(),
        }
    }

    /// Sets the attempt limit (at least 1).
    #[must_use]
    pub fn max_attempts(mut self, n: u32) -> Self {
        self.max_attempts = n.max(1);
        self
    }

    /// Resumes from saved delivery records.
    #[must_use]
    pub fn with_state(mut self, state: DeliveryState) -> Self {
        self.state = state;
        self
    }

    /// The delivery records so far.
    pub fn state(&self) -> &DeliveryState {
        &self.state
    }

    /// The transport.
    pub fn transport(&self) -> &T {
        &self.transport
    }

    fn send(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        let body = ingestion_body(batch);
        let mut attempts = 0;
        loop {
            attempts += 1;
            for id in batch.ids() {
                self.state.attempt(&id);
            }
            let response = match self.transport.post_json(INGESTION_PATH, &body) {
                Ok(r) => r,
                Err(message) => {
                    return batch
                        .ids()
                        .into_iter()
                        .map(|id| Delivery::Dropped {
                            id,
                            reason: DropReason::Transport {
                                message: message.clone(),
                            },
                        })
                        .collect()
                }
            };
            match interpret(response.status, &response.body, batch) {
                Attempt::Done(d) => return d,
                Attempt::Retry(status) if attempts >= self.max_attempts => {
                    return batch
                        .ids()
                        .into_iter()
                        .map(|id| Delivery::Dropped {
                            id,
                            reason: DropReason::RetriesExhausted { status, attempts },
                        })
                        .collect()
                }
                Attempt::Retry(_) => {}
            }
        }
    }
}

impl<T: HttpTransport> Exporter for LangfuseExporter<T> {
    fn name(&self) -> &str {
        "langfuse"
    }

    fn render(&self, batch: &ExportBatch) -> Result<Value, String> {
        Ok(ingestion_body(batch))
    }

    fn export(&mut self, batch: &ExportBatch) -> Vec<Delivery> {
        let (todo, mut out) = self.state.pending(batch);
        if !todo.is_empty() {
            let sent = self.send(&todo);
            for d in &sent {
                self.state.settle(d);
            }
            out.extend(sent);
        }
        in_order(batch, out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timestamps_are_rfc3339_utc() {
        assert_eq!(iso8601(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(iso8601(1_795_789_845_123), "2026-11-27T14:30:45.123Z");
        assert_eq!(iso8601(951_782_400_000), "2000-02-29T00:00:00.000Z");
    }
}
