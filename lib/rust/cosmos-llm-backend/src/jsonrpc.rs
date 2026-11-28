//! JSON-RPC 2.0 messages, one per line, as ACP and the Codex app-server
//! send them over stdio.
//!
//! Shared by the ACP client, the Codex app-server driver, and hosts that
//! *serve* ACP (agent-core's `exec --protocol acp`). Incoming messages need
//! no `"jsonrpc"` field (the Codex app-server omits it); outgoing ones carry
//! it, which every peer accepts.
//!
//! ```
//! use cosmos_llm_backend::jsonrpc::{parse, request, Incoming};
//! use serde_json::json;
//!
//! let msg = request(7, "session/new", json!({"cwd": "/repo"}));
//! assert!(matches!(parse(msg), Incoming::Request { method, .. } if method == "session/new"));
//! ```

use std::fmt;

use serde_json::{json, Value};

/// The method does not exist (or the peer does not offer it).
pub const METHOD_NOT_FOUND: i64 = -32601;
/// The request is not valid for the receiver's state.
pub const INVALID_REQUEST: i64 = -32600;
/// The params are wrong.
pub const INVALID_PARAMS: i64 = -32602;
/// The receiver failed while handling the request.
pub const INTERNAL_ERROR: i64 = -32603;

/// A JSON-RPC error object.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub struct RpcError {
    /// The error code.
    pub code: i64,
    /// What went wrong.
    pub message: String,
}

impl RpcError {
    /// An error.
    pub fn new(code: i64, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

impl fmt::Display for RpcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} (code {})", self.message, self.code)
    }
}

/// One message from the peer.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum Incoming {
    /// The answer to one of our requests.
    Response {
        /// Our request's id.
        id: Value,
        /// Its result or error.
        result: Result<Value, RpcError>,
    },
    /// The agent asks us something and waits for an answer.
    Request {
        /// The id to answer with.
        id: Value,
        /// The method.
        method: String,
        /// Its params (`null` when absent).
        params: Value,
    },
    /// The agent tells us something.
    Notification {
        /// The method.
        method: String,
        /// Its params (`null` when absent).
        params: Value,
    },
    /// Not JSON-RPC.
    Other(Value),
}

/// Classifies one message.
#[must_use]
pub fn parse(v: Value) -> Incoming {
    let method = v.get("method").and_then(Value::as_str).map(str::to_owned);
    let id = v.get("id").filter(|i| !i.is_null()).cloned();
    match (method, id) {
        (Some(method), Some(id)) => Incoming::Request {
            id,
            method,
            params: v.get("params").cloned().unwrap_or(Value::Null),
        },
        (Some(method), None) => Incoming::Notification {
            method,
            params: v.get("params").cloned().unwrap_or(Value::Null),
        },
        (None, Some(id)) => {
            let result = match v.get("error") {
                Some(e) => Err(RpcError {
                    code: e.get("code").and_then(Value::as_i64).unwrap_or(0),
                    message: e
                        .get("message")
                        .and_then(Value::as_str)
                        .map_or_else(|| e.to_string(), str::to_owned),
                }),
                None => Ok(v.get("result").cloned().unwrap_or(Value::Null)),
            };
            Incoming::Response { id, result }
        }
        (None, None) => Incoming::Other(v),
    }
}

/// A request.
#[must_use]
pub fn request(id: u64, method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
}

/// A notification.
#[must_use]
pub fn notification(method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "method": method, "params": params})
}

/// A successful response.
#[must_use]
pub fn response(id: Value, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

/// An error response.
#[must_use]
pub fn error_response(id: Value, code: i64, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_are_classified_by_method_and_id() {
        assert!(matches!(
            parse(json!({"jsonrpc": "2.0", "id": 3, "method": "session/request_permission", "params": {}})),
            Incoming::Request { method, .. } if method == "session/request_permission"
        ));
        assert!(matches!(
            parse(json!({"jsonrpc": "2.0", "method": "session/update", "params": {}})),
            Incoming::Notification { .. }
        ));
        assert_eq!(
            parse(json!({"jsonrpc": "2.0", "id": 1, "result": {"a": 1}})),
            Incoming::Response {
                id: json!(1),
                result: Ok(json!({"a": 1}))
            }
        );
        assert_eq!(
            parse(json!({"jsonrpc": "2.0", "id": 2, "error": {"code": -32601, "message": "nope"}})),
            Incoming::Response {
                id: json!(2),
                result: Err(RpcError {
                    code: METHOD_NOT_FOUND,
                    message: "nope".into()
                })
            }
        );
        assert!(matches!(parse(json!({"x": 1})), Incoming::Other(_)));
    }
}
