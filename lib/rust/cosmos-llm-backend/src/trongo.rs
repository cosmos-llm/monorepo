//! TrongoScript helpers for the IRs in this crate (feature `trongo`).
//!
//! TrongoScript values are `serde_json::Value`, so an IR loads from a `.trongo`
//! source by evaluating it and deserializing the result, and dumps as data
//! literals. The IR types themselves know nothing about this module.

use serde::{de::DeserializeOwned, Serialize};

/// Evaluates TrongoScript `src` and deserializes the resulting value.
///
/// No sandbox is mounted, so `include` and `read-file` fail.
///
/// # Errors
///
/// Returns a message when evaluation fails or the value does not match `T`.
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_backend::{trongo::from_trongo, Posture, Turn};
///
/// let t: Turn = from_trongo(r#"{:prompt "hi" :cwd "/tmp" :posture "unattended"}"#).unwrap();
/// assert_eq!(t.posture, Posture::Unattended);
/// ```
pub fn from_trongo<T: DeserializeOwned>(src: &str) -> Result<T, String> {
    let mut ctx = trongoscript::Context::new(trongoscript::EvalConfig::new());
    let v = trongoscript::eval_source(src, &mut ctx).map_err(|e| e.to_string())?;
    serde_json::from_value(v).map_err(|e| e.to_string())
}

/// Dumps an IR as inert TrongoScript data literals.
///
/// # Errors
///
/// Returns a message when `ir` cannot be serialized.
pub fn to_trongo<T: Serialize>(ir: &T) -> Result<String, String> {
    let v = serde_json::to_value(ir).map_err(|e| e.to_string())?;
    Ok(trongoscript::to_trongo_source_pretty(&sorted(v)))
}

/// `v` with every object's keys in sorted order, so the dump is the same
/// whether or not another crate in the build turns on serde_json's
/// `preserve_order`.
fn sorted(v: serde_json::Value) -> serde_json::Value {
    use serde_json::Value;
    match v {
        Value::Object(map) => {
            let mut entries: Vec<(String, Value)> = map.into_iter().collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            Value::Object(entries.into_iter().map(|(k, v)| (k, sorted(v))).collect())
        }
        Value::Array(items) => Value::Array(items.into_iter().map(sorted).collect()),
        other => other,
    }
}
