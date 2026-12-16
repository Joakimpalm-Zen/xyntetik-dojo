//! Headless automation primitives: JSON Schema structured output validation,
//! bidirectional `stream-json` stdin parsing, and `--print-timeout` helpers.

use crate::config::ThinkingLevel;
use anyhow::{Context, Result, anyhow};
use regex::Regex;
use serde_json::{Value, json};
use std::fs;
use std::path::Path;

/// Supported validation keywords in [`validate_against_schema`].
const SUPPORTED_VALIDATION_KEYWORDS: &[&str] = &[
    "type",
    "const",
    "enum",
    "allOf",
    "anyOf",
    "oneOf",
    "not",
    "required",
    "properties",
    "additionalProperties",
    "minProperties",
    "maxProperties",
    "items",
    "minItems",
    "maxItems",
    "uniqueItems",
    "minLength",
    "maxLength",
    "pattern",
    "minimum",
    "maximum",
    "exclusiveMinimum",
    "exclusiveMaximum",
    "multipleOf",
];

/// Non-validating JSON Schema metadata/annotation keywords safely ignored during validation.
const ANNOTATION_KEYWORDS: &[&str] = &[
    "$schema",
    "$id",
    "id",
    "$comment",
    "title",
    "description",
    "default",
    "examples",
    "readOnly",
    "writeOnly",
    "deprecated",
];

/// Rejects any unsupported JSON Schema keywords (and invalid `pattern` regexes) up front so
/// constraints such as `$ref`, `if`/`then`/`else`, `format`, etc. can never silently pass
/// client-side validation.
pub fn validate_supported_schema(schema: &Value) -> Result<()> {
    validate_schema_node(schema, "$")
}

fn validate_schema_node(schema: &Value, path: &str) -> Result<()> {
    if schema.is_boolean() {
        return Ok(());
    }
    let Some(obj) = schema.as_object() else {
        return Err(anyhow!(
            "invalid JSON Schema at {path}: expected object or boolean"
        ));
    };

    for (key, val) in obj {
        if !SUPPORTED_VALIDATION_KEYWORDS.contains(&key.as_str())
            && !ANNOTATION_KEYWORDS.contains(&key.as_str())
        {
            return Err(anyhow!(
                "unsupported JSON Schema keyword '{key}' at {path} (supported validation keywords: {})",
                SUPPORTED_VALIDATION_KEYWORDS.join(", ")
            ));
        }

        match key.as_str() {
            "pattern" => {
                let pat = val.as_str().ok_or_else(|| {
                    anyhow!("invalid JSON Schema at {path}.pattern: expected regex string")
                })?;
                Regex::new(pat).with_context(|| {
                    format!("invalid regex in JSON Schema at {path}.pattern: '{pat}'")
                })?;
            }
            "allOf" | "anyOf" | "oneOf" => {
                let arr = val.as_array().ok_or_else(|| {
                    anyhow!("invalid JSON Schema at {path}.{key}: expected array")
                })?;
                for (i, sub) in arr.iter().enumerate() {
                    validate_schema_node(sub, &format!("{path}.{key}[{i}]"))?;
                }
            }
            "not" => {
                validate_schema_node(val, &format!("{path}.not"))?;
            }
            "properties" => {
                let map = val.as_object().ok_or_else(|| {
                    anyhow!("invalid JSON Schema at {path}.properties: expected object")
                })?;
                for (prop, sub) in map {
                    validate_schema_node(sub, &format!("{path}.properties.{prop}"))?;
                }
            }
            "additionalProperties" => {
                if !val.is_boolean() {
                    validate_schema_node(val, &format!("{path}.additionalProperties"))?;
                }
            }
            "items" => {
                if val.is_array() {
                    return Err(anyhow!(
                        "unsupported JSON Schema tuple-style 'items' array at {path}.items"
                    ));
                }
                validate_schema_node(val, &format!("{path}.items"))?;
            }
            _ => {}
        }
    }
    Ok(())
}

/// Loads a JSON Schema from either an inline JSON object string (`{...}`) or a file path.
pub fn load_json_schema(spec: &str) -> Result<Value> {
    let trimmed = spec.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("--json-schema cannot be empty"));
    }
    let val: Value = if trimmed.starts_with('{') {
        serde_json::from_str(trimmed).context("invalid inline --json-schema JSON")?
    } else {
        let path = Path::new(trimmed);
        let raw = fs::read_to_string(path)
            .with_context(|| format!("failed to read --json-schema file '{}'", path.display()))?;
        serde_json::from_str(&raw)
            .with_context(|| format!("invalid JSON in --json-schema file '{}'", path.display()))?
    };
    if !val.is_object() {
        return Err(anyhow!("--json-schema root must be a JSON object"));
    }
    validate_supported_schema(&val)?;
    Ok(val)
}

/// Builds an OpenAI / Runner-compatible `response_format` payload for `--json-schema`.
pub fn build_schema_response_format(schema: &Value) -> Value {
    json!({
        "type": "json_schema",
        "json_schema": {
            "name": "deshi_structured_output",
            "strict": true,
            "schema": schema
        }
    })
}

/// Compact prompt suffix instructing the model to emit schema-conforming JSON only.
pub fn format_schema_instruction(schema: &Value) -> String {
    let compact = serde_json::to_string(schema).unwrap_or_else(|_| "{}".into());
    format!(
        "\n\n[Structured output required: Your final answer MUST be valid JSON matching this JSON Schema, with no surrounding prose or markdown fences:\n{compact}\n]"
    )
}

/// Extracts a JSON value from model output, stripping optional markdown code fences
/// or surrounding prose around a balanced top-level JSON object/array.
pub fn extract_json_value(text: &str) -> Result<Value> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("model returned empty output (expected JSON)"));
    }
    if let Ok(v) = serde_json::from_str::<Value>(trimmed) {
        return Ok(v);
    }
    // Try stripping a fenced ```json ... ``` block.
    if let Some(start) = trimmed.find("```") {
        let after_fence = &trimmed[start + 3..];
        let body_start = after_fence.find('\n').map(|i| i + 1).unwrap_or(0);
        let body = &after_fence[body_start..];
        if let Some(end) = body.find("```") {
            let candidate = body[..end].trim();
            if let Ok(v) = serde_json::from_str::<Value>(candidate) {
                return Ok(v);
            }
        }
    }
    // Fall back to first balanced `{...}` or `[...]` span.
    for (open, close) in [('{', '}'), ('[', ']')] {
        if let Some(start) = trimmed.find(open) {
            if let Some(end) = trimmed.rfind(close) {
                if end > start {
                    if let Ok(v) = serde_json::from_str::<Value>(&trimmed[start..=end]) {
                        return Ok(v);
                    }
                }
            }
        }
    }
    Err(anyhow!("output is not valid JSON"))
}

/// Validates a JSON value against core Draft-07/2020-12 JSON Schema keywords.
/// Rejects schemas containing unsupported validation keywords so constraints never pass silently.
pub fn validate_against_schema(value: &Value, schema: &Value) -> std::result::Result<(), Vec<String>> {
    if let Err(e) = validate_supported_schema(schema) {
        return Err(vec![e.to_string()]);
    }
    let mut errors = Vec::new();
    validate_node(value, schema, "$", &mut errors);
    if errors.is_empty() {
        Ok(())
    } else {
        Err(errors)
    }
}

fn validate_node(value: &Value, schema: &Value, path: &str, errors: &mut Vec<String>) {
    if let Some(b) = schema.as_bool() {
        if !b {
            errors.push(format!("{path}: schema is false (no value allowed)"));
        }
        return;
    }
    let Some(obj) = schema.as_object() else {
        return;
    };

    if let Some(expected_type) = obj.get("type") {
        let allowed_types: Vec<&str> = match expected_type {
            Value::String(s) => vec![s.as_str()],
            Value::Array(arr) => arr.iter().filter_map(Value::as_str).collect(),
            _ => Vec::new(),
        };
        if !allowed_types.is_empty() && !allowed_types.iter().any(|t| matches_json_type(value, t)) {
            errors.push(format!(
                "{path}: expected type {}, got {}",
                allowed_types.join("|"),
                json_type_name(value)
            ));
            return;
        }
    }

    if let Some(const_val) = obj.get("const") {
        if value != const_val {
            errors.push(format!("{path}: expected constant {const_val}, got {value}"));
        }
    }

    if let Some(enum_vals) = obj.get("enum").and_then(Value::as_array) {
        if !enum_vals.iter().any(|v| v == value) {
            errors.push(format!(
                "{path}: value {value} is not in enum {}",
                Value::Array(enum_vals.clone())
            ));
        }
    }

    if let Some(all_of) = obj.get("allOf").and_then(Value::as_array) {
        for sub in all_of {
            validate_node(value, sub, path, errors);
        }
    }

    if let Some(any_of) = obj.get("anyOf").and_then(Value::as_array) {
        let ok = any_of
            .iter()
            .any(|sub| validate_against_schema(value, sub).is_ok());
        if !ok {
            errors.push(format!("{path}: did not match any schema in anyOf"));
        }
    }

    if let Some(one_of) = obj.get("oneOf").and_then(Value::as_array) {
        let matched = one_of
            .iter()
            .filter(|sub| validate_against_schema(value, sub).is_ok())
            .count();
        if matched != 1 {
            errors.push(format!(
                "{path}: expected exactly 1 match in oneOf, matched {matched}"
            ));
        }
    }

    if let Some(not_schema) = obj.get("not") {
        if validate_against_schema(value, not_schema).is_ok() {
            errors.push(format!("{path}: value must not match 'not' schema"));
        }
    }

    match value {
        Value::Object(map) => {
            if let Some(min_p) = obj.get("minProperties").and_then(Value::as_u64) {
                if (map.len() as u64) < min_p {
                    errors.push(format!(
                        "{path}: expected at least {min_p} property(ies), got {}",
                        map.len()
                    ));
                }
            }
            if let Some(max_p) = obj.get("maxProperties").and_then(Value::as_u64) {
                if (map.len() as u64) > max_p {
                    errors.push(format!(
                        "{path}: expected at most {max_p} property(ies), got {}",
                        map.len()
                    ));
                }
            }
            if let Some(req) = obj.get("required").and_then(Value::as_array) {
                for key in req.iter().filter_map(Value::as_str) {
                    if !map.contains_key(key) {
                        errors.push(format!("{path}: missing required property '{key}'"));
                    }
                }
            }
            let props = obj.get("properties").and_then(Value::as_object);
            if let Some(props_map) = props {
                for (k, sub_schema) in props_map {
                    if let Some(v) = map.get(k) {
                        validate_node(v, sub_schema, &format!("{path}.{k}"), errors);
                    }
                }
            }
            if let Some(addl) = obj.get("additionalProperties") {
                for (k, v) in map {
                    let known = props.map(|p| p.contains_key(k)).unwrap_or(false);
                    if !known {
                        match addl {
                            Value::Bool(false) => {
                                errors.push(format!("{path}: additional property '{k}' is not allowed"));
                            }
                            Value::Object(_) => {
                                validate_node(v, addl, &format!("{path}.{k}"), errors);
                            }
                            _ => {}
                        }
                    }
                }
            }
        }
        Value::Array(items) => {
            if let Some(min_i) = obj.get("minItems").and_then(Value::as_u64) {
                if (items.len() as u64) < min_i {
                    errors.push(format!(
                        "{path}: expected at least {min_i} item(s), got {}",
                        items.len()
                    ));
                }
            }
            if let Some(max_i) = obj.get("maxItems").and_then(Value::as_u64) {
                if (items.len() as u64) > max_i {
                    errors.push(format!(
                        "{path}: expected at most {max_i} item(s), got {}",
                        items.len()
                    ));
                }
            }
            if obj.get("uniqueItems").and_then(Value::as_bool) == Some(true) {
                'outer: for i in 0..items.len() {
                    for j in (i + 1)..items.len() {
                        if items[i] == items[j] {
                            errors.push(format!("{path}: array items must be unique"));
                            break 'outer;
                        }
                    }
                }
            }
            if let Some(item_schema) = obj.get("items") {
                for (idx, item) in items.iter().enumerate() {
                    validate_node(item, item_schema, &format!("{path}[{idx}]"), errors);
                }
            }
        }
        Value::String(s) => {
            let char_len = s.chars().count() as u64;
            if let Some(min_l) = obj.get("minLength").and_then(Value::as_u64) {
                if char_len < min_l {
                    errors.push(format!(
                        "{path}: string length {char_len} is less than minLength {min_l}"
                    ));
                }
            }
            if let Some(max_l) = obj.get("maxLength").and_then(Value::as_u64) {
                if char_len > max_l {
                    errors.push(format!(
                        "{path}: string length {char_len} exceeds maxLength {max_l}"
                    ));
                }
            }
            if let Some(pat) = obj.get("pattern").and_then(Value::as_str) {
                match Regex::new(pat) {
                    Ok(re) => {
                        if !re.is_match(s) {
                            errors.push(format!("{path}: string '{s}' does not match pattern '{pat}'"));
                        }
                    }
                    Err(e) => errors.push(format!("{path}: invalid regex pattern '{pat}': {e}")),
                }
            }
        }
        Value::Number(num) => {
            if let Some(n) = num.as_f64() {
                if let Some(min_v) = obj.get("minimum").and_then(Value::as_f64) {
                    if n < min_v {
                        errors.push(format!("{path}: {n} is less than minimum {min_v}"));
                    }
                }
                if let Some(max_v) = obj.get("maximum").and_then(Value::as_f64) {
                    if n > max_v {
                        errors.push(format!("{path}: {n} exceeds maximum {max_v}"));
                    }
                }
                if let Some(ex_min) = obj.get("exclusiveMinimum").and_then(Value::as_f64) {
                    if n <= ex_min {
                        errors.push(format!(
                            "{path}: {n} must be strictly greater than exclusiveMinimum {ex_min}"
                        ));
                    }
                }
                if let Some(ex_max) = obj.get("exclusiveMaximum").and_then(Value::as_f64) {
                    if n >= ex_max {
                        errors.push(format!(
                            "{path}: {n} must be strictly less than exclusiveMaximum {ex_max}"
                        ));
                    }
                }
                if let Some(mult) = obj.get("multipleOf").and_then(Value::as_f64) {
                    if mult > 0.0 {
                        let q = n / mult;
                        if (q - q.round()).abs() > 1e-9 {
                            errors.push(format!("{path}: {n} is not a multiple of {mult}"));
                        }
                    }
                }
            }
        }
        _ => {}
    }
}

fn matches_json_type(val: &Value, expected: &str) -> bool {
    match expected {
        "object" => val.is_object(),
        "array" => val.is_array(),
        "string" => val.is_string(),
        "boolean" => val.is_boolean(),
        "null" => val.is_null(),
        "number" => val.is_number(),
        "integer" => {
            val.as_i64().is_some()
                || val.as_u64().is_some()
                || val
                    .as_f64()
                    .map(|f| f.is_finite() && f.fract() == 0.0)
                    .unwrap_or(false)
        }
        _ => true,
    }
}

fn json_type_name(val: &Value) -> &'static str {
    match val {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Number(_) => "number",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    }
}

/// Commands accepted over NDJSON stdin when `--input-format stream-json` or `--mode rpc` is active.
/// Supports Claude Code's `stream-json` envelope (`{"type":"user","message":{...}}`),
/// Pi-compatible RPC commands (`prompt`, `steer`, `follow_up`, `abort`, `get_state`,
/// `set_thinking`, `compact`, `quit`), and optional request `id` correlation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamInputCommand {
    Prompt(String),
    Steer(String),
    FollowUp(String),
    Abort,
    GetState,
    SetThinking(ThinkingLevel),
    Compact(Option<String>),
    Quit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamInputRequest {
    pub id: Option<String>,
    pub command_name: String,
    pub command: StreamInputCommand,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamParseError {
    pub id: Option<String>,
    pub command: String,
    pub message: String,
}

impl std::fmt::Display for StreamParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for StreamParseError {}

pub fn parse_stream_json_line(line: &str) -> Result<Option<StreamInputCommand>> {
    match parse_stream_json_request(line) {
        Ok(Some(req)) => Ok(Some(req.command)),
        Ok(None) => Ok(None),
        Err(err) => Err(anyhow!(err.message)),
    }
}

pub fn parse_stream_json_request(
    line: &str,
) -> std::result::Result<Option<StreamInputRequest>, StreamParseError> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    let val: Value = serde_json::from_str(trimmed).map_err(|e| StreamParseError {
        id: None,
        command: "parse".into(),
        message: format!("invalid JSON line on stream-json stdin: {e}"),
    })?;
    let Some(obj) = val.as_object() else {
        return Err(StreamParseError {
            id: None,
            command: "parse".into(),
            message: "stream-json input line must be a JSON object".into(),
        });
    };

    let raw_kind = obj
        .get("type")
        .and_then(Value::as_str)
        .unwrap_or("prompt")
        .trim()
        .to_ascii_lowercase();
    let id = match obj.get("id") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => {
            let t = s.trim();
            if t.is_empty() {
                None
            } else {
                Some(t.to_string())
            }
        }
        Some(Value::Number(n)) => Some(n.to_string()),
        Some(_) => {
            return Err(StreamParseError {
                id: None,
                command: raw_kind,
                message: "stream-json request 'id' must be a string or number".into(),
            });
        }
    };

    let make_err = |msg: String| StreamParseError {
        id: id.clone(),
        command: raw_kind.clone(),
        message: msg,
    };

    let (command_name, command) = match raw_kind.as_str() {
        "user" | "prompt" | "message" => {
            let text = extract_prompt_text(&val)
                .ok_or_else(|| make_err(format!("stream-json '{raw_kind}' event missing text/content")))?;
            ("prompt".to_string(), StreamInputCommand::Prompt(text))
        }
        "steer" => {
            let text = extract_prompt_text(&val)
                .ok_or_else(|| make_err("stream-json 'steer' event missing text/content".into()))?;
            ("steer".to_string(), StreamInputCommand::Steer(text))
        }
        "follow_up" | "followup" => {
            let text = extract_prompt_text(&val)
                .ok_or_else(|| make_err("stream-json 'follow_up' event missing text/content".into()))?;
            ("follow_up".to_string(), StreamInputCommand::FollowUp(text))
        }
        "abort" | "cancel" => ("abort".to_string(), StreamInputCommand::Abort),
        "get_state" | "state" => ("get_state".to_string(), StreamInputCommand::GetState),
        "set_thinking" | "set_thinking_level" => {
            let raw_level = obj
                .get("level")
                .or_else(|| obj.get("thinking"))
                .or_else(|| obj.get("value"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    make_err("stream-json 'set_thinking' missing 'level' (off|minimal|low|medium|high|xhigh|max)".into())
                })?;
            let level = ThinkingLevel::parse_str(raw_level).ok_or_else(|| {
                make_err(format!(
                    "invalid thinking level '{raw_level}' (expected: off, minimal, low, medium, high, xhigh, max)"
                ))
            })?;
            (
                "set_thinking".to_string(),
                StreamInputCommand::SetThinking(level),
            )
        }
        "compact" => {
            let instr = obj
                .get("instructions")
                .or_else(|| obj.get("customInstructions"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            ("compact".to_string(), StreamInputCommand::Compact(instr))
        }
        "quit" | "exit" | "shutdown" => ("quit".to_string(), StreamInputCommand::Quit),
        other => {
            return Err(make_err(format!(
                "unsupported stream-json input type '{other}'"
            )));
        }
    };

    Ok(Some(StreamInputRequest {
        id,
        command_name,
        command,
    }))
}

fn extract_prompt_text(val: &Value) -> Option<String> {
    if let Some(s) = val
        .get("text")
        .or_else(|| val.get("prompt"))
        .or_else(|| val.get("content"))
        .and_then(Value::as_str)
    {
        let t = s.trim();
        if !t.is_empty() {
            return Some(t.to_string());
        }
    }
    if let Some(msg) = val.get("message") {
        if let Some(s) = msg.as_str() {
            let t = s.trim();
            if !t.is_empty() {
                return Some(t.to_string());
            }
        }
        if let Some(s) = msg.get("content").and_then(Value::as_str) {
            let t = s.trim();
            if !t.is_empty() {
                return Some(t.to_string());
            }
        }
        if let Some(blocks) = msg.get("content").and_then(Value::as_array) {
            let joined: Vec<&str> = blocks
                .iter()
                .filter_map(|b| b.get("text").and_then(Value::as_str))
                .collect();
            let text = joined.join("\n");
            let t = text.trim();
            if !t.is_empty() {
                return Some(t.to_string());
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_json_schema_and_extracts_fenced_json() {
        let schema = load_json_schema(
            r#"{
                "type": "object",
                "required": ["status", "count"],
                "additionalProperties": false,
                "properties": {
                    "status": { "type": "string", "enum": ["ok", "fail"] },
                    "count": { "type": "integer", "minimum": 0 },
                    "tags": { "type": "array", "items": { "type": "string" } }
                }
            }"#,
        )
        .unwrap();

        let extracted =
            extract_json_value("Here is the result:\n```json\n{\"status\":\"ok\",\"count\":3,\"tags\":[\"a\"]}\n```")
                .unwrap();
        assert!(validate_against_schema(&extracted, &schema).is_ok());

        let bad = json!({"status": "maybe", "count": -1, "extra": true});
        let errs = validate_against_schema(&bad, &schema).unwrap_err();
        assert!(errs.iter().any(|e| e.contains("status")));
        assert!(errs.iter().any(|e| e.contains("count")));
        assert!(errs.iter().any(|e| e.contains("extra")));

        // `pattern` is enforced, and unsupported keywords like `$ref` / `if` are explicitly rejected.
        let pat_schema = load_json_schema(
            r#"{"type":"object","required":["code"],"properties":{"code":{"type":"string","pattern":"^[A-Z]{2}-[0-9]+$"}}}"#,
        )
        .unwrap();
        assert!(validate_against_schema(&json!({"code": "AB-123"}), &pat_schema).is_ok());
        assert!(validate_against_schema(&json!({"code": "bad"}), &pat_schema).is_err());

        let unsupported = load_json_schema(r#"{"type":"object","if":{"required":["a"]},"then":{"required":["b"]}}"#);
        assert!(unsupported.is_err());
        assert!(unsupported.unwrap_err().to_string().contains("unsupported JSON Schema keyword"));
    }

    #[test]
    fn parses_claude_and_deshi_stream_json_input_lines() {
        assert_eq!(
            parse_stream_json_line(
                r#"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"hello world"}]}}"#
            )
            .unwrap(),
            Some(StreamInputCommand::Prompt("hello world".into()))
        );
        assert_eq!(
            parse_stream_json_line(r#"{"type":"prompt","text":"next turn"}"#).unwrap(),
            Some(StreamInputCommand::Prompt("next turn".into()))
        );
        assert_eq!(
            parse_stream_json_line(r#"{"type":"steer","text":"focus on tests"}"#).unwrap(),
            Some(StreamInputCommand::Steer("focus on tests".into()))
        );
        assert_eq!(
            parse_stream_json_line(r#"{"type":"quit"}"#).unwrap(),
            Some(StreamInputCommand::Quit)
        );
    }

    #[test]
    fn parses_rpc_requests_with_id_correlation_and_commands() {
        let req = parse_stream_json_request(
            r#"{"id":"req-1","type":"get_state"}"#,
        )
        .unwrap()
        .unwrap();
        assert_eq!(req.id.as_deref(), Some("req-1"));
        assert_eq!(req.command_name, "get_state");
        assert_eq!(req.command, StreamInputCommand::GetState);

        let req_think = parse_stream_json_request(
            r#"{"id":42,"type":"set_thinking","level":"high"}"#,
        )
        .unwrap()
        .unwrap();
        assert_eq!(req_think.id.as_deref(), Some("42"));
        assert_eq!(req_think.command_name, "set_thinking");
        assert_eq!(req_think.command, StreamInputCommand::SetThinking(ThinkingLevel::High));

        let req_pi_prompt = parse_stream_json_request(
            r#"{"id":"p1","type":"prompt","message":"hello from pi rpc"}"#,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            req_pi_prompt.command,
            StreamInputCommand::Prompt("hello from pi rpc".into())
        );

        let req_fu = parse_stream_json_request(
            r#"{"id":"f1","type":"follow_up","message":"and check tests"}"#,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            req_fu.command,
            StreamInputCommand::FollowUp("and check tests".into())
        );

        let req_abort = parse_stream_json_request(r#"{"id":"a1","type":"abort"}"#)
            .unwrap()
            .unwrap();
        assert_eq!(req_abort.command, StreamInputCommand::Abort);

        let req_compact = parse_stream_json_request(
            r#"{"id":"c1","type":"compact","customInstructions":"keep file paths"}"#,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            req_compact.command,
            StreamInputCommand::Compact(Some("keep file paths".into()))
        );

        // Errors preserve the request id and command for correlated RPC error acks.
        let err = parse_stream_json_request(
            r#"{"id":"bad-1","type":"set_thinking","level":"turbo"}"#,
        )
        .unwrap_err();
        assert_eq!(err.id.as_deref(), Some("bad-1"));
        assert_eq!(err.command, "set_thinking");
        assert!(err.message.contains("invalid thinking level"));
    }
}
