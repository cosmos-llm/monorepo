//! TrongoScript helpers for the IRs in this crate (feature `trongo`).
//!
//! TrongoScript values are `serde_json::Value`, so a
//! [`TaggedGrammar`](crate::tagged::TaggedGrammar) loads from a `.trongo`
//! source by evaluating it and deserializing the result, and dumps as inert
//! data literals. The IR types know nothing about this module.

use serde::{de::DeserializeOwned, Serialize};

/// Evaluates TrongoScript `src` and deserializes the value into any IR.
///
/// # Errors
///
/// Returns a message when evaluation fails or the value does not match `T`.
///
/// # Examples
///
/// ```
/// use cosmos_llm_adapter::tagged::TaggedGrammar;
/// use cosmos_llm_adapter::trongo::{from_trongo, to_trongo};
///
/// let grammar: TaggedGrammar = from_trongo(
///     r#"{:top ["answer"] :tags [{:name "answer" :body "text"}]}"#,
/// )
/// .unwrap();
/// assert!(grammar.validate().is_ok());
/// let back: TaggedGrammar = from_trongo(&to_trongo(&grammar).unwrap()).unwrap();
/// assert_eq!(back, grammar);
/// ```
pub fn from_trongo<T: DeserializeOwned>(src: &str) -> Result<T, String> {
    let mut ctx = trongoscript::Context::new(trongoscript::EvalConfig::new());
    let v = trongoscript::eval_source(src, &mut ctx).map_err(|e| e.to_string())?;
    serde_json::from_value(v).map_err(|e| e.to_string())
}

/// Dumps any IR as TrongoScript data literals.
///
/// # Errors
///
/// Returns a message when `ir` cannot be serialized.
pub fn to_trongo<T: Serialize>(ir: &T) -> Result<String, String> {
    let v = serde_json::to_value(ir).map_err(|e| e.to_string())?;
    Ok(trongoscript::to_trongo_source_pretty(&v))
}
