use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::io::BufReader;
use tokio::process::{Child, ChildStdin, ChildStdout};

use crate::lsp_document::LspDocument;
use crate::lsp_transport::{read_message, rpc_request, write_message};

const NOTIFICATION_WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_DIAGNOSTICS_MESSAGES: usize = 256;

async fn write_with_timeout(writer: &mut (impl tokio::io::AsyncWrite + Unpin), message: &Value) -> Result<()> {
    tokio::time::timeout(NOTIFICATION_WRITE_TIMEOUT, async {
        write_message(writer, message).await
    })
    .await
    .context("Timed out writing language server notification")?
    .context("Failed to send language server notification")
}

/// Build the position-query params. Only textDocument/definition,
/// textDocument/references and textDocument/hover are permitted. References
/// additionally advertise context.includeDeclaration = true.
pub(crate) fn query_params(
    document: &LspDocument,
    method: &str,
    position: &Value,
) -> Result<Value> {
    match method {
        "textDocument/definition" | "textDocument/hover" | "textDocument/references" => {}
        _ => bail!("Unsupported position method: {method}"),
    }
    let mut params = json!({
        "textDocument": {"uri": document.uri},
        "position": position,
    });
    if method == "textDocument/references" {
        params["context"] = json!({"includeDeclaration": true});
    }
    Ok(params)
}

/// Build the textDocument/didOpen notification params.
pub(crate) fn did_open_params(document: &LspDocument) -> Value {
    json!({
        "textDocument": {
            "uri": document.uri,
            "languageId": document.language_id,
            "version": 1,
            "text": document.text,
        }
    })
}

/// Build the initialize request params with the client advertising UTF-16
/// position encoding support.
pub(crate) fn initialize_params(process_id: u32, root_uri: &str) -> serde_json::Value {
    json!({
        "processId": process_id,
        "rootUri": root_uri,
        "capabilities": {
            "general": {
                "positionEncodings": ["utf-16"],
            },
        },
    })
}

/// Validate the server's explicit position encoding choice.
///
/// The server selects a single `capabilities.positionEncoding` string. An
/// omitted field is accepted; any other explicit value is rejected.
pub(crate) fn position_encoding_acceptable(capabilities: &serde_json::Value) -> Result<()> {
    let Some(selected) = capabilities.get("positionEncoding") else {
        return Ok(());
    };
    let Some(encoding) = selected.as_str() else {
        bail!("Language server returned invalid positionEncoding");
    };
    if encoding != "utf-16" {
        bail!("Language server selected position encoding: {encoding}");
    }
    Ok(())
}

#[derive(Debug, PartialEq)]
pub(crate) enum DiagnosticsMatch {
    /// `textDocument/publishDiagnostics` for this document: the diagnostics array.
    Accept(Value),
    /// Something that does not belong to this document's publishDiagnostics stream.
    Ignore,
    /// A server request we must answer with -32601: the original id.
    ServerRequest(Value),
}

/// Classify a framed message for the push-diagnostics stream.
///
/// Only `textDocument/publishDiagnostics` with the exact URI, and an absent or
/// 1 version, is accepted; its diagnostics array is returned (absent field is
/// treated as an empty array). Other documents, stale versions,
/// notifications and responses are ignored, and server requests yield
/// DiagnosticsMatch::ServerRequest for -32601 answers.
pub(crate) fn match_diagnostics_message(message: &Value, uri: &str) -> DiagnosticsMatch {
    if message.get("method").is_some() && message.get("id").is_some() {
        return DiagnosticsMatch::ServerRequest(message["id"].clone());
    }
    if message.get("method").and_then(|m| m.as_str()) != Some("textDocument/publishDiagnostics") {
        return DiagnosticsMatch::Ignore;
    }
    let params = message.get("params").unwrap_or(&Value::Null);
    let Some(message_uri) = params.get("uri").and_then(|u| u.as_str()) else {
        return DiagnosticsMatch::Ignore;
    };
    if message_uri != uri {
        return DiagnosticsMatch::Ignore;
    }
    if let Some(version) = params.get("version") {
        if version.as_u64() != Some(1) {
            return DiagnosticsMatch::Ignore;
        }
    }
    let diagnostics = params.get("diagnostics").cloned().unwrap_or_else(|| json!([]));
    if diagnostics.is_array() {
        DiagnosticsMatch::Accept(diagnostics)
    } else {
        DiagnosticsMatch::Ignore
    }
}

/// A started language server process with its framing IO and next request id.
pub(crate) struct LspProcess {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    #[allow(dead_code)]
    next_id: u64,
}

impl LspProcess {
    /// Start the language server and complete the initialize handshake.
    ///
    /// Spawns the server with an explicit program and arguments (no shell),
    /// project root as cwd, piped stdin/stdout, null stderr, and kill-on-drop.
    /// Returns an error if startup fails; the child is then dropped (and
    /// killed via kill_on_drop). Returns `Self` only after a successful
    /// initialize exchange.
    pub(crate) async fn start(program: &str, args: &[&str], root: &Path) -> Result<Self> {
        let absolute_root = std::path::absolute(root).context("Resolving project root")?;
        let root_uri = reqwest::Url::from_directory_path(absolute_root.as_path())
            .map_err(|_| anyhow::anyhow!("Computing root URI"))?
            .to_string();
        let process_id = std::process::id();

        let mut child = tokio::process::Command::new(program)
            .args(args)
            .current_dir(absolute_root.as_path())
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .context("Spawning language server")?;

        let mut stdin = child.stdin.take().context("Language server stdin unavailable")?;
        let stdout = child.stdout.take().context("Language server stdout unavailable")?;
        let mut stdout = BufReader::new(stdout);

        let params = initialize_params(process_id, &root_uri);
        let result = rpc_request(&mut stdout, &mut stdin, 1, "initialize", params)
            .await
            .context("Language server handshake failed")?;

        // Reject a server that explicitly selects a non-UTF-16 encoding.
        position_encoding_acceptable(result.get("capabilities").unwrap_or(&Value::Null))?;

        let notification = json!({
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": {},
        });
        write_with_timeout(&mut stdin, &notification).await?;

        Ok(Self {
            child,
            stdin,
            stdout,
            next_id: 2,
        })
    }

    /// Broadcast a position query against an opened document and close it.
    #[allow(dead_code)]
    pub(crate) async fn query_position(
        &mut self,
        document: &LspDocument,
        method: &str,
        position: Value,
    ) -> Result<Value> {
        let params = query_params(document, method, &position)?;

        let did_open = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": did_open_params(document),
        });
        write_with_timeout(&mut self.stdin, &did_open).await?;

        let id = self.next_request_id();
        let result = rpc_request(&mut self.stdout, &mut self.stdin, id, method, params).await;
        // On RPC error, return immediately; the caller discards this process.
        let result = result.context("Language server position query failed")?;

        let did_close = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didClose",
            "params": {"textDocument": {"uri": document.uri}},
        });
        write_with_timeout(&mut self.stdin, &did_close).await?;

        Ok(result)
    }

    /// Read push diagnostics for a document.
    ///
    /// Opens the document, reads up to 256 framed messages within a 5-second
    /// bound, accepts only `textDocument/publishDiagnostics` with the exact
    /// URI and an absent or 1 version, answers server requests with -32601,
    /// and closes the document on success. Other documents, stale versions,
    /// notifications and unmatched responses are ignored. On timeout or error
    /// returns a clear error and leaves the caller to discard this process.
    #[allow(dead_code)]
    pub(crate) async fn diagnostics(&mut self, document: &LspDocument) -> Result<Value> {
        let did_open = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": did_open_params(document),
        });
        write_with_timeout(&mut self.stdin, &did_open).await?;

        let future = async {
            let mut received = 0usize;
            loop {
                received += 1;
                if received > MAX_DIAGNOSTICS_MESSAGES {
                    bail!("Too many messages received before publishDiagnostics ({MAX_DIAGNOSTICS_MESSAGES})");
                }
                let message = read_message(&mut self.stdout).await?;
                match match_diagnostics_message(&message, document.uri.as_str()) {
                    DiagnosticsMatch::Accept(diagnostics) => return Ok(diagnostics),
                    DiagnosticsMatch::Ignore => continue,
                    DiagnosticsMatch::ServerRequest(id) => {
                        let response = json!({
                            "jsonrpc": "2.0",
                            "id": id,
                            "error": {
                                "code": -32601,
                                "message": "Method not found",
                            },
                        });
                        write_message(&mut self.stdin, &response).await?;
                        continue;
                    }
                }
            }
        };

        let diagnostics = tokio::time::timeout(NOTIFICATION_WRITE_TIMEOUT, future)
            .await
            .context("Timed out waiting for publishDiagnostics")?
            .context("Failed to read diagnostics")?;

        let did_close = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didClose",
            "params": {"textDocument": {"uri": document.uri}},
        });
        write_with_timeout(&mut self.stdin, &did_close).await?;

        Ok(diagnostics)
    }

    /// The next request id for future queries.
    #[allow(dead_code)]
    pub(crate) fn next_request_id(&mut self) -> u64 {
        let id = self.next_id;
        self.next_id += 1;
        id
    }

    #[allow(dead_code)]
    pub(crate) fn child(&self) -> &Child {
        &self.child
    }

    #[allow(dead_code)]
    pub(crate) fn stdout(&mut self) -> &mut BufReader<ChildStdout> {
        &mut self.stdout
    }

    #[allow(dead_code)]
    pub(crate) fn stdin(&mut self) -> &mut ChildStdin {
        &mut self.stdin
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn initialize_params_advertises_utf16_position_encodings() {
        let params = initialize_params(1234, "file:///test");
        assert_eq!(params["processId"], 1234);
        assert_eq!(params["rootUri"], "file:///test");
        assert_eq!(
            params["capabilities"]["general"]["positionEncodings"],
            json!(["utf-16"])
        );
    }

    #[test]
    fn position_encoding_check_accepts_utf16_and_omitted() {
        assert!(position_encoding_acceptable(&json!({})).is_ok());
        assert!(position_encoding_acceptable(&json!({"positionEncoding": "utf-16"})).is_ok());
        assert!(position_encoding_acceptable(&json!({"positionEncoding": "utf-8"})).is_err());
    }

    #[test]
    fn query_params_include_declaration_context_only_for_references() {
        let doc = test_document();
        let position = json!({"line": 0, "character": 1});

        let hover = query_params(&doc, "textDocument/hover", &position).unwrap();
        assert_eq!(hover["textDocument"]["uri"], "file:///test/file.py");
        assert_eq!(hover["position"], position);
        assert!(hover.get("context").is_none());

        let references = query_params(&doc, "textDocument/references", &position).unwrap();
        assert_eq!(references["textDocument"]["uri"], "file:///test/file.py");
        assert_eq!(references["position"], position);
        assert_eq!(references["context"]["includeDeclaration"], true);

        assert!(query_params(&doc, "textDocument/definition", &position).unwrap().get("context").is_none());
        assert!(query_params(&doc, "textDocument/formatting", &position).is_err());
    }

    #[test]
    fn did_open_params_carry_uri_language_id_version_and_text() {
        let doc = test_document();
        let params = did_open_params(&doc);
        assert_eq!(params["textDocument"]["uri"], "file:///test/file.py");
        assert_eq!(params["textDocument"]["languageId"], "python");
        assert_eq!(params["textDocument"]["version"], 1);
        assert_eq!(params["textDocument"]["text"], "let ø = 2;\n");
    }

    fn test_document() -> LspDocument {
        LspDocument {
            uri: "file:///test/file.py".to_string(),
            text: "let ø = 2;\n".to_string(),
            language_id: "python",
        }
    }

    #[test]
    fn match_diagnostics_accepts_matching_and_ignores_mismatches() {
        let doc = test_document();
        let uri = doc.uri.as_str();
        let diagnostics = json!([{"range": {"start": {"line": 0, "character": 0}}, "severity": 1, "message": "typo"}]);

        let ok_message = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "diagnostics": diagnostics},
        });
        assert_eq!(
            match_diagnostics_message(&ok_message, uri),
            DiagnosticsMatch::Accept(diagnostics.clone())
        );

        let versioned = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "version": 1, "diagnostics": diagnostics},
        });
        assert_eq!(
            match_diagnostics_message(&versioned, uri),
            DiagnosticsMatch::Accept(diagnostics.clone())
        );

        // Wrong URI.
        let wrong_uri = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/publishDiagnostics",
            "params": {"uri": "file:///test/OTHER.py", "diagnostics": diagnostics},
        });
        assert_eq!(
            match_diagnostics_message(&wrong_uri, uri),
            DiagnosticsMatch::Ignore
        );

        // Stale version.
        let stale = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "version": 2, "diagnostics": diagnostics},
        });
        assert_eq!(match_diagnostics_message(&stale, uri), DiagnosticsMatch::Ignore);

        // Empty matching diagnostics.
        let empty = json!({
            "jsonrpc": "2.0",
            "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "diagnostics": []},
        });
        assert_eq!(
            match_diagnostics_message(&empty, uri),
            DiagnosticsMatch::Accept(json!([]))
        );

        // Notifications and unrelated responses are ignored.
        let notification = json!({"jsonrpc": "2.0", "method": "window/logMessage", "params": {"text": "hi"}});
        assert_eq!(match_diagnostics_message(&notification, uri), DiagnosticsMatch::Ignore);
        let response = json!({"jsonrpc": "2.0", "id": 99, "result": {}});
        assert_eq!(match_diagnostics_message(&response, uri), DiagnosticsMatch::Ignore);

        // Server requests yield the original id for a -32601 answer.
        let ask = json!({"jsonrpc": "2.0", "id": 7, "method": "client/registerCapability", "params": {}});
        assert_eq!(
            match_diagnostics_message(&ask, uri),
            DiagnosticsMatch::ServerRequest(json!(7))
        );
    }

    #[tokio::test]
    async fn start_fails_cleanly_for_missing_program() {
        let root = Path::new("/nonexistent-xyntetik-lsp-root");
        let err = LspProcess::start("definitely-not-a-real-language-server", &[], root)
            .await
            .err()
            .expect("missing program must fail");
        assert!(err.to_string().contains("Spawning language server"));
    }
}
