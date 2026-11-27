//! A small JSON Schema check for answers.
//!
//! Enough for the schemas people write for questions: `type` (one or a
//! list), `enum`, `const`, object `properties` and `required`, and array
//! `items`. Keywords it does not know are ignored, so a richer schema is
//! checked only as far as these go.

use serde_json::Value;

/// Checks `value` against `schema`. `null` and `{}` accept anything.
///
/// # Errors
///
/// Returns a message naming the first mismatch and where it is (`$.name`).
///
/// # Examples
///
/// ```rust
/// use cosmos_llm_tool::human_input::validate_answer;
/// use serde_json::json;
///
/// let schema = json!({
///     "type": "object",
///     "properties": {"size": {"type": "string", "enum": ["s", "m"]}},
///     "required": ["size"],
/// });
/// assert!(validate_answer(&schema, &json!({"size": "m"})).is_ok());
/// assert_eq!(
///     validate_answer(&schema, &json!({})).unwrap_err(),
///     "$: missing required field \"size\""
/// );
/// assert!(validate_answer(&schema, &json!({"size": "xl"})).is_err());
/// ```
pub fn validate_answer(schema: &Value, value: &Value) -> Result<(), String> {
    check(schema, value, "$")
}

fn check(schema: &Value, value: &Value, at: &str) -> Result<(), String> {
    let Value::Object(s) = schema else {
        return Ok(());
    };
    if let Some(t) = s.get("type") {
        let types: Vec<&str> = match t {
            Value::String(one) => vec![one.as_str()],
            Value::Array(many) => many.iter().filter_map(Value::as_str).collect(),
            _ => Vec::new(),
        };
        if !types.is_empty() && !types.iter().any(|t| has_type(t, value)) {
            return Err(format!(
                "{at}: expected {}, got {}",
                types.join(" or "),
                type_name(value)
            ));
        }
    }
    if let Some(Value::Array(options)) = s.get("enum") {
        if !options.contains(value) {
            let list: Vec<String> = options.iter().map(Value::to_string).collect();
            return Err(format!("{at}: must be one of {}", list.join(", ")));
        }
    }
    if let Some(c) = s.get("const") {
        if c != value {
            return Err(format!("{at}: must be {c}"));
        }
    }
    if let Value::Object(fields) = value {
        if let Some(Value::Array(required)) = s.get("required") {
            for name in required.iter().filter_map(Value::as_str) {
                if !fields.contains_key(name) {
                    return Err(format!("{at}: missing required field {name:?}"));
                }
            }
        }
        if let Some(Value::Object(props)) = s.get("properties") {
            for (name, sub) in props {
                if let Some(v) = fields.get(name) {
                    check(sub, v, &format!("{at}.{name}"))?;
                }
            }
        }
    }
    if let (Value::Array(items), Some(sub)) = (value, s.get("items")) {
        for (i, v) in items.iter().enumerate() {
            check(sub, v, &format!("{at}[{i}]"))?;
        }
    }
    Ok(())
}

fn has_type(t: &str, v: &Value) -> bool {
    match t {
        "null" => v.is_null(),
        "boolean" => v.is_boolean(),
        "string" => v.is_string(),
        "number" => v.is_number(),
        "integer" => v.is_i64() || v.is_u64(),
        "array" => v.is_array(),
        "object" => v.is_object(),
        _ => true,
    }
}

fn type_name(v: &Value) -> &'static str {
    match v {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Number(n) if n.is_f64() => "number",
        Value::Number(_) => "integer",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn types_and_nesting() {
        assert!(validate_answer(&Value::Null, &json!([1])).is_ok());
        assert!(validate_answer(&json!({}), &json!("x")).is_ok());
        assert!(validate_answer(&json!({"type": "boolean"}), &json!(true)).is_ok());
        assert_eq!(
            validate_answer(&json!({"type": "boolean"}), &json!("yes")).unwrap_err(),
            "$: expected boolean, got string"
        );
        assert!(validate_answer(&json!({"type": ["string", "null"]}), &json!(null)).is_ok());
        assert!(validate_answer(&json!({"type": "integer"}), &json!(1.5)).is_err());
        assert!(validate_answer(&json!({"type": "number"}), &json!(1)).is_ok());
        let tags = json!({"type": "array", "items": {"type": "string"}});
        assert_eq!(
            validate_answer(&tags, &json!(["a", 2])).unwrap_err(),
            "$[1]: expected string, got integer"
        );
        let nested = json!({"type": "object", "properties": {"a": {"const": 1}}});
        assert_eq!(
            validate_answer(&nested, &json!({"a": 2})).unwrap_err(),
            "$.a: must be 1"
        );
    }
}
