//! JSON-RPC 2.0 messages, one per line, as ACP sends them over stdio.

use std::fmt;

use serde_json::{json, Value};

/// The method does not exist (or the client does not offer it).
pub(crate) const METHOD_NOT_FOUND: i64 = -32601;

/// A JSON-RPC error object.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct RpcError {
    pub(crate) code: i64,
    pub(crate) message: String,
}

impl fmt::Display for RpcError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} (code {})", self.message, self.code)
    }
}

/// One message from the agent.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum Incoming {
    /// The answer to one of our requests.
    Response {
        id: Value,
        result: Result<Value, RpcError>,
    },
    /// The agent asks us something and waits for an answer.
    Request {
        id: Value,
        method: String,
        params: Value,
    },
    /// The agent tells us something.
    Notification { method: String, params: Value },
    /// Not JSON-RPC.
    Other(Value),
}

/// Classifies one message.
pub(crate) fn parse(v: Value) -> Incoming {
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

pub(crate) fn request(id: u64, method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
}

pub(crate) fn notification(method: &str, params: Value) -> Value {
    json!({"jsonrpc": "2.0", "method": method, "params": params})
}

pub(crate) fn response(id: Value, result: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "result": result})
}

pub(crate) fn error_response(id: Value, code: i64, message: &str) -> Value {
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
