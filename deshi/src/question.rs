//! Structured interactive user-question tool (`ask_user`) for Deshi.
//!
//! Allows the model to ask the owner for an explicit decision with 2 to 4 concrete
//! options plus an optional free-text answer. In interactive panes, renders a numbered
//! picker and notifies Dojo (`Notification` / `agent_needs_input`) so the pane is marked
//! as needing the owner. In non-interactive / print mode, fails with a clear message and
//! never guesses.

use crate::runner::{ToolDefinition, ToolFunctionDef};
use crate::ui::Theme;
use anyhow::{Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::io::{self, BufRead, Write};

pub const ASK_USER_TOOL_NAME: &str = "ask_user";
pub const MIN_QUESTION_OPTIONS: usize = 2;
pub const MAX_QUESTION_OPTIONS: usize = 4;
pub const MAX_QUESTION_DISPLAY_CHARS: usize = 240;
pub const MAX_OPTION_LABEL_DISPLAY_CHARS: usize = 100;
pub const MAX_OPTION_DESC_DISPLAY_CHARS: usize = 160;

/// Strips ANSI/VT escape sequences (CSI, OSC, DCS/SOS/PM/APC, 2-byte ESC), removes C0/C1
/// control and bidi-override characters, collapses embedded newlines/whitespace to single
/// spaces, and bounds the rendered plain text to `max_chars` characters.
pub fn sanitize_picker_text(raw: &str, max_chars: usize) -> String {
    let stripped = strip_escape_sequences(raw);
    let mut collapsed = String::with_capacity(stripped.len());
    let mut prev_ws = true;
    for ch in stripped.chars() {
        if matches!(
            ch,
            '\u{202A}'..='\u{202E}'
                | '\u{2066}'..='\u{2069}'
                | '\u{200E}'
                | '\u{200F}'
                | '\u{061C}'
        ) {
            continue;
        }
        if ch == '\r' || ch == '\n' || ch == '\t' || ch.is_whitespace() || matches!(ch, '\u{0085}' | '\u{2028}' | '\u{2029}') {
            if !prev_ws {
                collapsed.push(' ');
                prev_ws = true;
            }
            continue;
        }
        if ch.is_control() {
            continue;
        }
        collapsed.push(ch);
        prev_ws = false;
    }
    let trimmed = collapsed.trim();
    if max_chars == 0 {
        return String::new();
    }
    let count = trimmed.chars().count();
    if count <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

fn strip_escape_sequences(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            match chars.peek().copied() {
                // CSI: ESC [ ... <0x40..=0x7E>
                Some('[') => {
                    chars.next();
                    for c in chars.by_ref() {
                        if ('@'..='~').contains(&c) {
                            break;
                        }
                    }
                }
                // OSC / DCS / SOS / PM / APC: terminated by BEL (\x07) or ST (ESC \)
                Some(']' | 'P' | 'X' | '^' | '_') => {
                    chars.next();
                    while let Some(c) = chars.next() {
                        if c == '\x07' {
                            break;
                        }
                        if c == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                // 2-byte escape sequence (e.g. ESC c, ESC 7, ESC 8)
                Some(_) => {
                    chars.next();
                }
                None => {}
            }
            continue;
        }
        // 8-bit C1 CSI (U+009B) / OSC (U+009D)
        if ch == '\u{009b}' {
            for c in chars.by_ref() {
                if ('@'..='~').contains(&c) {
                    break;
                }
            }
            continue;
        }
        if ch == '\u{009d}' {
            for c in chars.by_ref() {
                if c == '\x07' || c == '\u{009c}' {
                    break;
                }
            }
            continue;
        }
        out.push(ch);
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuestionOption {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserQuestion {
    pub question: String,
    pub options: Vec<QuestionOption>,
    pub allow_free_text: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UserQuestionOutcome {
    Selected {
        index: usize,
        label: String,
    },
    FreeText(String),
    Cancelled,
}

/// Returns the tool definition schema for `ask_user`.
pub fn ask_user_tool_definition() -> ToolDefinition {
    ToolDefinition {
        tool_type: "function".into(),
        function: ToolFunctionDef {
            name: ASK_USER_TOOL_NAME.into(),
            description: "Ask the user for a decision with 2 to 4 concrete options and an optional free-text answer. Use only when a genuine choice or clarification requires user input; unavailable in non-interactive print mode.".into(),
            parameters: json!({
                "type": "object",
                "properties": {
                    "question": {
                        "type": "string",
                        "description": "Clear, concise question for the user to decide"
                    },
                    "options": {
                        "type": "array",
                        "minItems": MIN_QUESTION_OPTIONS,
                        "maxItems": MAX_QUESTION_OPTIONS,
                        "description": "Two to four distinct options (each either a string or {\"label\": \"...\", \"description\": \"...\"})",
                        "items": {
                            "oneOf": [
                                { "type": "string" },
                                {
                                    "type": "object",
                                    "properties": {
                                        "label": { "type": "string" },
                                        "description": { "type": "string" }
                                    },
                                    "required": ["label"]
                                }
                            ]
                        }
                    },
                    "allow_free_text": {
                        "type": "boolean",
                        "description": "Allow the user to enter a custom free-text answer (default: true)"
                    }
                },
                "required": ["question", "options"]
            }),
        },
    }
}

/// Validates and parses tool arguments for `ask_user`.
pub fn parse_user_question(args: &Value) -> Result<UserQuestion> {
    let question = args
        .get("question")
        .and_then(Value::as_str)
        .map(|s| sanitize_picker_text(s, MAX_QUESTION_DISPLAY_CHARS))
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("ask_user requires a non-empty 'question' string"))?;

    let raw_options = args
        .get("options")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            anyhow!(
                "ask_user requires an 'options' array with {MIN_QUESTION_OPTIONS} to {MAX_QUESTION_OPTIONS} choices"
            )
        })?;

    if raw_options.len() < MIN_QUESTION_OPTIONS || raw_options.len() > MAX_QUESTION_OPTIONS {
        return Err(anyhow!(
            "ask_user requires between {MIN_QUESTION_OPTIONS} and {MAX_QUESTION_OPTIONS} options (got {})",
            raw_options.len()
        ));
    }

    let mut options = Vec::with_capacity(raw_options.len());
    let mut seen = HashSet::new();
    for (i, item) in raw_options.iter().enumerate() {
        let (label, description) = match item {
            Value::String(s) => (sanitize_picker_text(s, MAX_OPTION_LABEL_DISPLAY_CHARS), None),
            Value::Object(obj) => {
                let lbl = obj
                    .get("label")
                    .or_else(|| obj.get("title"))
                    .and_then(Value::as_str)
                    .map(|s| sanitize_picker_text(s, MAX_OPTION_LABEL_DISPLAY_CHARS))
                    .unwrap_or_default();
                let desc = match obj.get("description") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(s)) => {
                        let clean = sanitize_picker_text(s, MAX_OPTION_DESC_DISPLAY_CHARS);
                        if clean.is_empty() {
                            None
                        } else {
                            Some(clean)
                        }
                    }
                    Some(_) => {
                        return Err(anyhow!(
                            "ask_user option #{} 'description' must be a string",
                            i + 1
                        ));
                    }
                };
                (lbl, desc)
            }
            _ => {
                return Err(anyhow!(
                    "ask_user option #{} must be a string or {{\"label\", \"description\"}} object",
                    i + 1
                ));
            }
        };
        if label.is_empty() {
            return Err(anyhow!("ask_user option #{} cannot be empty", i + 1));
        }
        let key = label.to_ascii_lowercase();
        if !seen.insert(key) {
            return Err(anyhow!("ask_user options must be distinct (duplicate '{label}')"));
        }
        options.push(QuestionOption { label, description });
    }

    let allow_free_text = match args.get("allow_free_text") {
        None | Some(Value::Null) => true,
        Some(Value::Bool(b)) => *b,
        Some(_) => return Err(anyhow!("ask_user 'allow_free_text' must be a boolean")),
    };

    Ok(UserQuestion {
        question,
        options,
        allow_free_text,
    })
}

/// Renders the structured question picker box for display in the pane.
/// All model-supplied fields are sanitized to bounded single-line plain text so
/// control sequences or embedded line breaks cannot escape or spoof the picker.
pub fn format_question_picker(q: &UserQuestion, theme: Theme) -> String {
    let mut out = String::new();
    let safe_q = sanitize_picker_text(&q.question, MAX_QUESTION_DISPLAY_CHARS);
    out.push_str(&format!(
        "\n{} {}\n",
        theme.bold_cyan("?"),
        theme.bold(&safe_q)
    ));
    for (idx, opt) in q.options.iter().enumerate() {
        let safe_label = sanitize_picker_text(&opt.label, MAX_OPTION_LABEL_DISPLAY_CHARS);
        let safe_desc = opt
            .description
            .as_deref()
            .map(|d| sanitize_picker_text(d, MAX_OPTION_DESC_DISPLAY_CHARS))
            .filter(|d| !d.is_empty());
        match safe_desc {
            Some(desc) => {
                out.push_str(&format!(
                    "  {} {} — {}\n",
                    theme.cyan(&format!("{})", idx + 1)),
                    safe_label,
                    theme.dim(&desc)
                ));
            }
            None => {
                out.push_str(&format!(
                    "  {} {}\n",
                    theme.cyan(&format!("{})", idx + 1)),
                    safe_label
                ));
            }
        }
    }
    if q.allow_free_text {
        out.push_str(&format!(
            "  {} {}\n",
            theme.cyan(&format!("{})", q.options.len() + 1)),
            theme.dim("Other (type a custom answer)")
        ));
    }
    out
}

enum InputResolution {
    Done(UserQuestionOutcome),
    NeedFreeText,
    Invalid(String),
}

fn resolve_picker_line(q: &UserQuestion, line: &str) -> InputResolution {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return InputResolution::Done(UserQuestionOutcome::Cancelled);
    }
    if let Ok(num) = trimmed.parse::<usize>() {
        if num >= 1 && num <= q.options.len() {
            return InputResolution::Done(UserQuestionOutcome::Selected {
                index: num - 1,
                label: q.options[num - 1].label.clone(),
            });
        }
        if q.allow_free_text && num == q.options.len() + 1 {
            return InputResolution::NeedFreeText;
        }
        let max_choice = if q.allow_free_text {
            q.options.len() + 1
        } else {
            q.options.len()
        };
        return InputResolution::Invalid(format!(
            "Please enter a number from 1 to {max_choice}{}.",
            if q.allow_free_text {
                " or type a custom answer"
            } else {
                ""
            }
        ));
    }
    if q.allow_free_text {
        InputResolution::Done(UserQuestionOutcome::FreeText(trimmed.to_string()))
    } else {
        InputResolution::Invalid(format!(
            "Free-text answers are disabled for this question. Enter a number from 1 to {}.",
            q.options.len()
        ))
    }
}

/// Runs the interactive question picker on stdio.
pub fn prompt_user_question(q: &UserQuestion, theme: Theme) -> UserQuestionOutcome {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = stdin.lock();
    let mut writer = stdout.lock();
    prompt_user_question_with_io(q, theme, &mut reader, &mut writer)
}

/// Runs the interactive question picker against arbitrary `BufRead`/`Write` streams (testable offline).
pub fn prompt_user_question_with_io<R: BufRead, W: Write>(
    q: &UserQuestion,
    theme: Theme,
    reader: &mut R,
    writer: &mut W,
) -> UserQuestionOutcome {
    let _ = write!(writer, "{}", format_question_picker(q, theme));
    let max_choice = if q.allow_free_text {
        q.options.len() + 1
    } else {
        q.options.len()
    };
    let prompt_label = if q.allow_free_text {
        format!("Choose [1-{max_choice}] or type answer (Enter to cancel): ")
    } else {
        format!("Choose [1-{max_choice}] (Enter to cancel): ")
    };

    loop {
        let _ = write!(writer, "{}", theme.cyan(&prompt_label));
        let _ = writer.flush();
        let mut line = String::new();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return UserQuestionOutcome::Cancelled,
            Ok(_) => {}
        }
        match resolve_picker_line(q, &line) {
            InputResolution::Done(outcome) => return outcome,
            InputResolution::NeedFreeText => {
                let _ = write!(writer, "{}", theme.cyan("Your answer (Enter to cancel): "));
                let _ = writer.flush();
                let mut custom = String::new();
                match reader.read_line(&mut custom) {
                    Ok(0) | Err(_) => return UserQuestionOutcome::Cancelled,
                    Ok(_) => {
                        let t = custom.trim();
                        if t.is_empty() {
                            return UserQuestionOutcome::Cancelled;
                        }
                        return UserQuestionOutcome::FreeText(t.to_string());
                    }
                }
            }
            InputResolution::Invalid(msg) => {
                let _ = writeln!(writer, "{}", theme.yellow(&msg));
            }
        }
    }
}

/// Formats a [`UserQuestionOutcome`] into `(ok, tool_output, ui_summary)`.
pub fn format_question_outcome(
    q: &UserQuestion,
    outcome: &UserQuestionOutcome,
) -> (bool, String, String) {
    match outcome {
        UserQuestionOutcome::Selected { index, label } => {
            let body = serde_json::to_string_pretty(&json!({
                "question": q.question,
                "answer_type": "option",
                "selected_index": index + 1,
                "answer": label,
            }))
            .unwrap_or_else(|_| format!("User selected option {}: {label}", index + 1));
            (true, body, format!("selected #{}: {label}", index + 1))
        }
        UserQuestionOutcome::FreeText(text) => {
            let body = serde_json::to_string_pretty(&json!({
                "question": q.question,
                "answer_type": "free_text",
                "selected_index": null,
                "answer": text,
            }))
            .unwrap_or_else(|_| format!("User answered: {text}"));
            (true, body, format!("custom answer: {text}"))
        }
        UserQuestionOutcome::Cancelled => (
            false,
            "User cancelled the question without providing an answer.".to_string(),
            "cancelled".to_string(),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn validates_question_option_bounds_and_formats() {
        // Accepts 2..=4 options in both string and {label, description} forms.
        let q = parse_user_question(&json!({
            "question": "Which database should we use?",
            "options": [
                { "label": "SQLite", "description": "Embedded file DB" },
                "Postgres"
            ]
        }))
        .unwrap();
        assert_eq!(q.options.len(), 2);
        assert_eq!(q.options[0].label, "SQLite");
        assert_eq!(q.options[0].description.as_deref(), Some("Embedded file DB"));
        assert_eq!(q.options[1].label, "Postgres");
        assert!(q.allow_free_text);

        // Rejects <2 options, >4 options, empty question, and duplicate labels.
        assert!(parse_user_question(&json!({ "question": "", "options": ["A", "B"] })).is_err());
        assert!(parse_user_question(&json!({ "question": "Q?", "options": ["Only one"] })).is_err());
        assert!(
            parse_user_question(&json!({ "question": "Q?", "options": ["1", "2", "3", "4", "5"] }))
                .is_err()
        );
        assert!(
            parse_user_question(&json!({ "question": "Q?", "options": ["Same", "same"] })).is_err()
        );
        assert!(
            parse_user_question(&json!({
                "question": "Q?",
                "options": ["A", "B"],
                "allow_free_text": "false"
            }))
            .is_err()
        );
        assert!(
            parse_user_question(&json!({
                "question": "Q?",
                "options": [{ "label": "A", "description": 123 }, "B"]
            }))
            .is_err()
        );
    }

    #[test]
    fn interactive_picker_handles_option_free_text_other_validation_and_cancel() {
        let q = parse_user_question(&json!({
            "question": "Pick storage backend",
            "options": [
                { "label": "SQLite", "description": "Local file" },
                { "label": "JSONL", "description": "Append-only log" }
            ]
        }))
        .unwrap();
        let theme = Theme::new(false);

        // 1. Pick numbered option 2.
        let mut out = Vec::new();
        let res = prompt_user_question_with_io(&q, theme, &mut Cursor::new("2\n"), &mut out);
        assert_eq!(
            res,
            UserQuestionOutcome::Selected {
                index: 1,
                label: "JSONL".into()
            }
        );
        let rendered = String::from_utf8(out).unwrap();
        assert!(rendered.contains("Pick storage backend"));
        assert!(rendered.contains("1) SQLite — Local file"));
        assert!(rendered.contains("3) Other (type a custom answer)"));

        // 2. Pick option 3 ("Other") then enter custom free-text answer.
        let mut out2 = Vec::new();
        let res2 = prompt_user_question_with_io(
            &q,
            theme,
            &mut Cursor::new("3\nUse DuckDB instead\n"),
            &mut out2,
        );
        assert_eq!(res2, UserQuestionOutcome::FreeText("Use DuckDB instead".into()));

        // 3. Direct free-text input when allow_free_text is true.
        let mut out3 = Vec::new();
        let res3 = prompt_user_question_with_io(
            &q,
            theme,
            &mut Cursor::new("Keep in memory\n"),
            &mut out3,
        );
        assert_eq!(res3, UserQuestionOutcome::FreeText("Keep in memory".into()));

        // 4. Out-of-range number reprompts, then valid pick succeeds.
        let mut out4 = Vec::new();
        let res4 = prompt_user_question_with_io(
            &q,
            theme,
            &mut Cursor::new("9\n1\n"),
            &mut out4,
        );
        assert_eq!(
            res4,
            UserQuestionOutcome::Selected {
                index: 0,
                label: "SQLite".into()
            }
        );
        assert!(String::from_utf8(out4).unwrap().contains("from 1 to 3"));

        // 5. Empty Enter cancels cleanly.
        let mut out5 = Vec::new();
        let res5 = prompt_user_question_with_io(&q, theme, &mut Cursor::new("\n"), &mut out5);
        assert_eq!(res5, UserQuestionOutcome::Cancelled);

        // 6. allow_free_text=false rejects non-numeric text and reprompts.
        let strict = parse_user_question(&json!({
            "question": "Proceed?",
            "options": ["Yes", "No"],
            "allow_free_text": false
        }))
        .unwrap();
        let mut out6 = Vec::new();
        let res6 = prompt_user_question_with_io(
            &strict,
            theme,
            &mut Cursor::new("maybe\n2\n"),
            &mut out6,
        );
        assert_eq!(
            res6,
            UserQuestionOutcome::Selected {
                index: 1,
                label: "No".into()
            }
        );
        assert!(String::from_utf8(out6).unwrap().contains("Free-text answers are disabled"));
    }

    #[test]
    fn picker_sanitizes_ansi_control_sequences_multiline_and_overlong_fields() {
        // Control-only question or option labels are rejected.
        assert!(
            parse_user_question(&json!({
                "question": "\x1b[2J\x1b[H\r\n",
                "options": ["A", "B"]
            }))
            .is_err()
        );
        assert!(
            parse_user_question(&json!({
                "question": "Pick one",
                "options": ["\x1b]0;spoof\x07\x08", "B"]
            }))
            .is_err()
        );

        let long_desc = "D".repeat(MAX_OPTION_DESC_DISPLAY_CHARS + 50);
        let q = UserQuestion {
            question: "Deploy\x1b[2J\x1b[1A\r\nnow?\x1b]0;pwned\x07\u{202E}!".into(),
            options: vec![
                QuestionOption {
                    label: "Safe\n  2) Fake choice\x1b[31m!".into(),
                    description: Some(format!("Line1\r\nLine2\x07 {long_desc}")),
                },
                QuestionOption {
                    label: "Abort\u{009B}2K".into(),
                    description: None,
                },
            ],
            allow_free_text: true,
        };

        let rendered = format_question_picker(&q, Theme::new(false));
        assert!(!rendered.contains('\x1b'), "must strip ESC sequences: {rendered:?}");
        assert!(!rendered.contains('\x07'), "must strip BEL: {rendered:?}");
        assert!(!rendered.contains('\r'), "must strip CR: {rendered:?}");
        assert!(!rendered.contains('\u{202E}'), "must strip bidi overrides: {rendered:?}");
        assert!(!rendered.contains('\u{009B}'), "must strip C1 CSI: {rendered:?}");

        // Picker must have exactly 4 non-empty lines: question + 2 options + Other.
        let lines: Vec<&str> = rendered.lines().filter(|l| !l.is_empty()).collect();
        assert_eq!(lines.len(), 4, "multiline injection must not split picker rows: {lines:?}");
        assert!(lines[0].starts_with("? Deploy now?!"));
        assert!(lines[1].starts_with("  1) Safe 2) Fake choice! — Line1 Line2 "));
        assert!(lines[1].ends_with('…'));
        assert_eq!(lines[2], "  2) Abort");
        assert!(lines[3].starts_with("  3) Other"));
    }
}
