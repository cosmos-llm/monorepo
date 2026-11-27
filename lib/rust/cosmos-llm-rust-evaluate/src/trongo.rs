//! TrongoScript helpers for the IRs in this crate (feature `trongo`).
//!
//! TrongoScript values are `serde_json::Value`, so an IR such as a
//! [`LintPack`](crate::lint::LintPack) loads from a `.trongo` source by
//! evaluating it and deserializing the result, and dumps as inert data
//! literals. The IR types know nothing about this module.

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
/// use cosmos_llm_evaluate::lint::{LintPack, Linter};
/// use cosmos_llm_evaluate::trongo::{from_trongo, to_trongo};
///
/// let pack: LintPack = from_trongo(
///     r#"{:v 1 :rules [{:id "no-hype" :severity :p1 :patterns ["(?i)revolutionary"] :message "Hype."}]}"#,
/// )
/// .unwrap();
/// assert_eq!(Linter::from_pack(&pack).unwrap().run("A revolutionary tool").len(), 1);
/// let back: LintPack = from_trongo(&to_trongo(&pack).unwrap()).unwrap();
/// assert_eq!(back, pack);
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
