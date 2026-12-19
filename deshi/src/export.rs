use crate::runner::ChatMessage;
use crate::session::SessionEntry;
use crate::spill::{copy_outputs, output_directory, remove_outputs, rewrite_reference};
use crate::telemetry::SessionMetrics;
use anyhow::{Context, Result, anyhow};
use chrono::Utc;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

/// Encodes `bytes` as standard RFC 4648 base64 (zero extra crate dependencies).
pub fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

/// Builds an OSC 52 terminal clipboard escape sequence so `/copy` and `Ctrl+X`
/// work locally, over SSH, and inside Dojo panes.
pub fn osc52_sequence(text: &str) -> String {
    format!("\x1b]52;c;{}\x07", base64_encode(text.as_bytes()))
}

/// Emits an OSC 52 clipboard sequence directly to stdout and flushes immediately.
pub fn copy_via_osc52(text: &str) -> io::Result<()> {
    let seq = osc52_sequence(text);
    let mut out = io::stdout().lock();
    out.write_all(seq.as_bytes())?;
    out.flush()
}

/// Finds the latest non-empty assistant answer in the conversation history,
/// preserving exact leading/trailing indentation while skipping whitespace-only turns.
pub fn last_assistant_text(messages: &[ChatMessage]) -> Option<String> {
    messages.iter().rev().find_map(|m| {
        if m.role == "assistant" {
            m.content
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string)
        } else {
            None
        }
    })
}

fn escape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Renders the active conversation branch as a self-contained HTML transcript.
pub fn render_session_html(
    session_id: &str,
    model: &str,
    cwd: &Path,
    messages: &[ChatMessage],
    metrics: &SessionMetrics,
) -> String {
    let mut html = String::new();
    html.push_str("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n");
    html.push_str(&format!(
        "<title>Deshi Session {}</title>\n",
        escape_html(session_id)
    ));
    html.push_str(
        "<style>\
        body{font-family:ui-sans-serif,system-ui,sans-serif;background:#e8e3cd;color:#16232a;max-width:920px;margin:2rem auto;padding:0 1.25rem;line-height:1.5}\
        header{border-bottom:1px solid #c5bea5;padding-bottom:1rem;margin-bottom:1.5rem}\
        .meta{color:#514d45;font-size:.9rem}\
        .msg{background:#dfdbc3;border:1px solid #c5bea5;border-radius:8px;padding:.85rem 1rem;margin:.85rem 0}\
        .msg.user{border-left:4px solid #2a47bc}\
        .msg.assistant{border-left:4px solid #0b5e54}\
        .msg.tool,.msg.system{border-left:4px solid #8f8770;font-size:.92rem}\
        .role{font-weight:700;text-transform:uppercase;font-size:.75rem;letter-spacing:.05em;margin-bottom:.35rem;color:#514d45}\
        pre{white-space:pre-wrap;word-break:break-word;margin:0;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.9rem}\
        </style>\n</head>\n<body>\n",
    );
    html.push_str(&format!(
        "<header><h1>Deshi Session {}</h1><div class=\"meta\">model: {} &middot; cwd: {} &middot; turns: {} &middot; tokens: {}</div></header>\n",
        escape_html(session_id),
        escape_html(model),
        escape_html(&cwd.display().to_string()),
        metrics.turns,
        metrics.total_tokens()
    ));

    for msg in messages {
        let role = escape_html(&msg.role);
        let mut body = String::new();
        if let Some(content) = &msg.content {
            if !content.is_empty() {
                body.push_str(&escape_html(content));
            }
        }
        if let Some(tcs) = &msg.tool_calls {
            for tc in tcs {
                if !body.is_empty() {
                    body.push('\n');
                }
                body.push_str(&escape_html(&format!(
                    "[tool_call {}({})]",
                    tc.function.name, tc.function.arguments
                )));
            }
        }
        if msg.role == "system" || msg.role == "tool" {
            let label = msg
                .name
                .as_deref()
                .map(|n| format!("{role} ({})", escape_html(n)))
                .unwrap_or_else(|| role.clone());
            html.push_str(&format!(
                "<section class=\"msg {role}\"><details><summary class=\"role\">{label}</summary><pre>{body}</pre></details></section>\n"
            ));
        } else {
            html.push_str(&format!(
                "<section class=\"msg {role}\"><div class=\"role\">{role}</div><pre>{body}</pre></section>\n"
            ));
        }
    }

    html.push_str("</body>\n</html>\n");
    html
}

/// Renders the active conversation branch as JSONL (Header + Message entries).
pub fn render_session_jsonl(
    session_id: &str,
    model: &str,
    base_url: &str,
    cwd: &Path,
    messages: &[ChatMessage],
) -> Result<String> {
    let mut out = String::new();
    let now = Utc::now();
    let header = SessionEntry::Header {
        id: session_id.to_string(),
        created_at: now,
        cwd: cwd.display().to_string(),
        model: model.to_string(),
        base_url: base_url.to_string(),
    };
    out.push_str(&serde_json::to_string(&header)?);
    out.push('\n');

    let mut parent: Option<String> = None;
    for (i, msg) in messages.iter().enumerate() {
        let id = format!("e{:04}", i + 1);
        let entry = SessionEntry::Message {
            id: Some(id.clone()),
            parent_id: parent.clone(),
            timestamp: now,
            message: msg.clone(),
        };
        out.push_str(&serde_json::to_string(&entry)?);
        out.push('\n');
        parent = Some(id);
    }
    Ok(out)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportFormat {
    Html,
    Jsonl,
}

/// Resolves `/export [path|html|jsonl]` into `(destination_path, format)`.
pub fn resolve_export_target(cwd: &Path, session_id: &str, arg: &str) -> (PathBuf, ExportFormat) {
    let trimmed = arg.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("html") {
        return (
            cwd.join(format!("deshi-{session_id}.html")),
            ExportFormat::Html,
        );
    }
    if trimmed.eq_ignore_ascii_case("jsonl") {
        return (
            cwd.join(format!("deshi-{session_id}.jsonl")),
            ExportFormat::Jsonl,
        );
    }
    let raw = PathBuf::from(trimmed);
    let path = if raw.is_absolute() { raw } else { cwd.join(raw) };
    let fmt = match path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .as_deref()
    {
        Some("jsonl") | Some("json") => ExportFormat::Jsonl,
        _ => ExportFormat::Html,
    };
    (path, fmt)
}

fn write_new_file(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
        .map_err(|e| {
            if e.kind() == io::ErrorKind::AlreadyExists {
                anyhow!(
                    "Refusing to overwrite existing file {}; pass a new path",
                    path.display()
                )
            } else {
                anyhow!(e).context(format!("Failed to create {}", path.display()))
            }
        })?;
    file.write_all(content.as_bytes())
        .with_context(|| format!("Failed to write {}", path.display()))?;
    Ok(())
}

/// Offline HTML export. Only the two paths supplied by the caller are used
/// for file I/O. Treat all paths and identifiers in the session as display text.
pub fn export_file(source: &Path, output: &Path) -> Result<()> {
    let mut header = None;
    let mut metrics = SessionMetrics::default();
    let (session, messages) = crate::session::SessionStore::load_observing(
        source.to_owned(),
        |entry| match entry {
            SessionEntry::Header { model, cwd, .. } => header = Some((model.clone(), cwd.clone())),
            SessionEntry::Telemetry { turn, .. } => {
                metrics.turns += 1;
                metrics.prompt_tokens = metrics.prompt_tokens.saturating_add(turn.prompt_tokens);
                metrics.completion_tokens = metrics.completion_tokens.saturating_add(turn.completion_tokens);
            }
            _ => {}
        },
    )?;
    let (model, cwd) = header.context("Missing Deshi session header")?;
    metrics.prompt_tokens.checked_add(metrics.completion_tokens).context("Invalid session token count")?;
    let html = render_session_html(&session.id, &model, Path::new(&cwd), &messages, &metrics);
    write_new_file(output, &html)
}

/// Writes an exported HTML or JSONL session transcript to disk (refuses to overwrite existing files).
#[allow(clippy::too_many_arguments)]
pub fn write_session_export(
    cwd: &Path,
    session_id: &str,
    model: &str,
    base_url: &str,
    messages: &[ChatMessage],
    metrics: &SessionMetrics,
    arg: &str,
) -> Result<(PathBuf, ExportFormat)> {
    write_session_export_with_outputs(cwd, session_id, model, base_url, messages, metrics, arg, None)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn write_session_export_with_outputs(
    cwd: &Path,
    session_id: &str,
    model: &str,
    base_url: &str,
    messages: &[ChatMessage],
    metrics: &SessionMetrics,
    arg: &str,
    spill_dir: Option<&Path>,
) -> Result<(PathBuf, ExportFormat)> {
    let (path, fmt) = resolve_export_target(cwd, session_id, arg);
    let attachments = output_directory(&path);
    let mut exported_messages;
    let messages = if let Some(spill_dir) = spill_dir {
        exported_messages = messages.to_vec();
        let relative = Path::new(attachments.file_name().unwrap_or_default());
        for message in &mut exported_messages {
            rewrite_reference(message, spill_dir, relative);
        }
        &exported_messages
    } else {
        messages
    };
    let body = match fmt {
        ExportFormat::Html => render_session_html(session_id, model, cwd, messages, metrics),
        ExportFormat::Jsonl => render_session_jsonl(session_id, model, base_url, cwd, messages)?,
    };

    let copied = match spill_dir {
        Some(dir) => {
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent)?;
            }
            copy_outputs(dir, &attachments)?
        }
        None => false,
    };
    if let Err(error) = write_new_file(&path, &body) {
        if copied {
            let _ = remove_outputs(&attachments);
        }
        return Err(error);
    }
    Ok((path, fmt))
}

/// Writes a debug snapshot (metadata, telemetry, rendered lines, and full messages JSON).
/// Refuses to overwrite an existing file.
#[allow(clippy::too_many_arguments)]
pub fn write_debug_log(
    cwd: &Path,
    session_id: &str,
    model: &str,
    base_url: &str,
    messages: &[ChatMessage],
    metrics: &SessionMetrics,
    rendered_lines: &[String],
    arg: &str,
) -> Result<PathBuf> {
    let trimmed = arg.trim();
    let path = if trimmed.is_empty() {
        cwd.join(format!("deshi-debug-{session_id}.log"))
    } else {
        let raw = PathBuf::from(trimmed);
        if raw.is_absolute() { raw } else { cwd.join(raw) }
    };

    let mut out = String::new();
    out.push_str("=== Deshi Debug Log ===\n");
    out.push_str(&format!("timestamp: {}\n", Utc::now().to_rfc3339()));
    out.push_str(&format!("session_id: {session_id}\n"));
    out.push_str(&format!("model: {model}\n"));
    out.push_str(&format!("base_url: {base_url}\n"));
    out.push_str(&format!("cwd: {}\n", cwd.display()));
    out.push_str(&format!("message_count: {}\n", messages.len()));
    out.push_str("\n=== Telemetry ===\n");
    out.push_str(&serde_json::to_string_pretty(metrics)?);
    out.push_str("\n\n=== Rendered Lines ===\n");
    if rendered_lines.is_empty() {
        out.push_str("(none captured)\n");
    } else {
        for line in rendered_lines {
            out.push_str(line);
            out.push('\n');
        }
    }
    out.push_str("\n=== Messages ===\n");
    out.push_str(&serde_json::to_string_pretty(messages)?);
    out.push('\n');

    write_new_file(&path, &out)?;
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn osc52_encodes_clipboard_payload() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(base64_encode(b"hello world"), "aGVsbG8gd29ybGQ=");
        assert_eq!(osc52_sequence("hello world"), "\x1b]52;c;aGVsbG8gd29ybGQ=\x07");
    }

    #[test]
    fn finds_latest_non_empty_assistant_message_preserving_indentation() {
        let msgs = vec![
            ChatMessage::system("sys"),
            ChatMessage::user("hi"),
            ChatMessage::assistant(Some("first answer".into()), None),
            ChatMessage::assistant(None, None),
            ChatMessage::user("follow up"),
            ChatMessage::assistant(Some("    indented code\n    line 2".into()), None),
            ChatMessage::assistant(Some("   \n  ".into()), None),
        ];
        assert_eq!(
            last_assistant_text(&msgs).as_deref(),
            Some("    indented code\n    line 2")
        );
        assert_eq!(last_assistant_text(&[ChatMessage::user("only user")]), None);
    }

    #[test]
    fn export_copies_spill_files_and_uses_portable_references() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().join("live.jsonl.outputs");
        let mut spill = crate::spill::SpillWriter::new(&source).unwrap();
        spill.append("the full output\n").unwrap();
        let result = ChatMessage::tool_result("call", "bash", spill.finish().unwrap());
        let (export, _) = write_session_export_with_outputs(
            temp.path(), "session", "model", "http://localhost", &[result],
            &SessionMetrics::default(), "export.jsonl", Some(&source)
        ).unwrap();
        let attachments = output_directory(&export);
        let copied = fs::read_dir(attachments).unwrap().next().unwrap().unwrap().path();
        assert_eq!(fs::read_to_string(&copied).unwrap(), "the full output\n");
        let transcript = fs::read_to_string(&export).unwrap();
        assert!(transcript.contains(&format!("export.jsonl.outputs/{}", copied.file_name().unwrap().to_string_lossy())));
        assert!(!transcript.contains("live.jsonl.outputs"));
        let import_dir = temp.path().join("imported");
        let (imported, active) = crate::session::SessionStore::import_from_path_in(
            &export, temp.path(), Some(&import_dir)
        ).unwrap();
        let imported_outputs = output_directory(imported.path.as_deref().unwrap());
        assert!(active[0].content.as_deref().unwrap().contains(&imported_outputs.display().to_string()));
        assert_eq!(
            fs::read_to_string(imported_outputs.join(copied.file_name().unwrap())).unwrap(),
            "the full output\n"
        );
    }

    #[test]
    fn exports_html_jsonl_and_debug_log() {
        let dir = tempdir().unwrap();
        let msgs = vec![
            ChatMessage::system("system prompt"),
            ChatMessage::user("check <script>alert(1)</script>"),
            ChatMessage::assistant(Some("Safe & sound".into()), None),
        ];
        let metrics = SessionMetrics {
            turns: 1,
            prompt_tokens: 100,
            completion_tokens: 25,
            ..Default::default()
        };

        let (html_path, html_fmt) = write_session_export(
            dir.path(),
            "sess1",
            "kvist-14b",
            "http://127.0.0.1:8080/v1",
            &msgs,
            &metrics,
            "",
        )
        .unwrap();
        assert_eq!(html_fmt, ExportFormat::Html);
        let html = fs::read_to_string(&html_path).unwrap();
        assert!(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
        assert!(html.contains("Safe &amp; sound"));
        assert!(!html.contains("<script>alert(1)</script>"));

        let (jsonl_path, jsonl_fmt) = write_session_export(
            dir.path(),
            "sess1",
            "kvist-14b",
            "http://127.0.0.1:8080/v1",
            &msgs,
            &metrics,
            "jsonl",
        )
        .unwrap();
        assert_eq!(jsonl_fmt, ExportFormat::Jsonl);
        let jsonl = fs::read_to_string(&jsonl_path).unwrap();
        let lines: Vec<&str> = jsonl.lines().collect();
        assert_eq!(lines.len(), 4); // header + 3 messages
        for line in lines {
            let _: SessionEntry = serde_json::from_str(line).unwrap();
        }

        let dbg_path = write_debug_log(
            dir.path(),
            "sess1",
            "kvist-14b",
            "http://127.0.0.1:8080/v1",
            &msgs,
            &metrics,
            &["❯ hi".into(), "Safe & sound".into()],
            "",
        )
        .unwrap();
        let dbg = fs::read_to_string(&dbg_path).unwrap();
        assert!(dbg.contains("=== Deshi Debug Log ==="));
        assert!(dbg.contains("=== Rendered Lines ==="));
        assert!(dbg.contains("❯ hi"));
        assert!(dbg.contains("Safe & sound"));
        assert!(dbg.contains("\"turns\": 1"));

        // Second write to the same paths must refuse to overwrite.
        let export_dup = write_session_export(
            dir.path(),
            "sess1",
            "kvist-14b",
            "http://127.0.0.1:8080/v1",
            &msgs,
            &metrics,
            "",
        );
        assert!(export_dup.is_err());
        assert!(export_dup.unwrap_err().to_string().contains("Refusing to overwrite"));

        let dbg_dup = write_debug_log(
            dir.path(),
            "sess1",
            "kvist-14b",
            "http://127.0.0.1:8080/v1",
            &msgs,
            &metrics,
            &[],
            "",
        );
        assert!(dbg_dup.is_err());
        assert!(dbg_dup.unwrap_err().to_string().contains("Refusing to overwrite"));
    }
}
