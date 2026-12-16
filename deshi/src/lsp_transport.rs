use anyhow::{Context, Result, anyhow, bail};
use serde_json::Value;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

const MAX_HEADER: usize = 8 * 1024;
const MAX_MESSAGE: usize = 8 * 1024 * 1024;

pub(crate) async fn write_message(
    writer: &mut (impl AsyncWrite + Unpin),
    message: &Value,
) -> Result<()> {
    let body = serde_json::to_vec(message)?;
    if body.len() > MAX_MESSAGE {
        bail!("Language server request exceeds {MAX_MESSAGE} bytes");
    }
    writer
        .write_all(format!("Content-Length: {}\r\n\r\n", body.len()).as_bytes())
        .await?;
    writer.write_all(&body).await?;
    writer.flush().await?;
    Ok(())
}

pub(crate) async fn read_message(reader: &mut (impl AsyncRead + Unpin)) -> Result<Value> {
    let mut header = Vec::new();
    while !header.ends_with(b"\r\n\r\n") {
        if header.len() == MAX_HEADER {
            bail!("Language server header exceeds {MAX_HEADER} bytes");
        }
        header.push(
            reader
                .read_u8()
                .await
                .context("Language server closed its output")?,
        );
    }

    let mut length = None;
    for line in std::str::from_utf8(&header)?
        .split("\r\n")
        .filter(|line| !line.is_empty())
    {
        let (key, value) = line
            .split_once(':')
            .ok_or_else(|| anyhow!("Malformed language server header"))?;
        if key.eq_ignore_ascii_case("Content-Length") {
            if length.is_some() {
                bail!("Language server provided duplicate Content-Length headers");
            }
            length = Some(
                value
                    .trim()
                    .parse::<usize>()
                    .context("Invalid language server Content-Length")?,
            );
        }
    }
    let length = length.ok_or_else(|| anyhow!("Missing language server Content-Length"))?;
    if length > MAX_MESSAGE {
        bail!("Language server response exceeds {MAX_MESSAGE} bytes");
    }
    let mut body = vec![0; length];
    reader
        .read_exact(&mut body)
        .await
        .context("Incomplete language server response")?;
    serde_json::from_slice(&body).context("Invalid language server JSON")
}


const EXPECTED_RPC_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
const MAX_RPC_MESSAGES: usize = 256;

/// Send a JSON-RPC 2.0 request and return the matching response's result.
///
/// Incoming notifications and responses with unmatched ids are skipped. If the
/// server sends its own request (method plus id), we answer it with JSON-RPC
/// -32601 (Method not found) and keep waiting. At most 256 received messages
/// are processed, all within a 5-second bound over write and read.
pub(crate) async fn rpc_request(
    reader: &mut (impl AsyncRead + Unpin),
    writer: &mut (impl AsyncWrite + Unpin),
    id: u64,
    method: &str,
    params: Value,
) -> Result<Value> {
    let request = serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": method,
        "params": params,
    });

    let future = async {
        write_message(writer, &request).await?;
        for _ in 0..MAX_RPC_MESSAGES {
            let message = read_message(reader).await?;
            // A server request (method plus id): not implemented here, so
            // answer with -32601 using that id and keep waiting.
            if message.get("method").is_some() && message.get("id").is_some() {
                let response = serde_json::json!({
                    "jsonrpc": "2.0",
                    "id": message["id"].clone(),
                    "error": {
                        "code": -32601,
                        "message": "Method not found",
                    },
                });
                write_message(writer, &response).await?;
                continue;
            }
            // Notifications and unmatched responses are skipped.
            let Some(message_id) = message.get("id") else { continue };
            if message_id != &Value::from(id) {
                continue;
            }
            if let Some(error) = message.get("error") {
                let code = error.get("code").cloned().unwrap_or(Value::Null);
                let text = error.get("message").cloned().unwrap_or(Value::Null);
                bail!("JSON-RPC error {code}: {text}");
            }
            if let Some(result) = message.get("result") {
                return Ok(result.clone());
            }
            bail!("JSON-RPC response missing result and error");
        }
        bail!("Too many messages received before matching response ({MAX_RPC_MESSAGES})");
    };

    let inner = tokio::time::timeout(EXPECTED_RPC_TIMEOUT, future)
        .await
        .context("Timed out waiting for language server response")?;
    inner
}

/// LSP positions use zero-based lines and UTF-16 code units by default.

pub(crate) fn utf16_column(line: &str, one_based_column: usize) -> Result<usize> {
    let count = one_based_column
        .checked_sub(1)
        .ok_or_else(|| anyhow!("Columns start at 1"))?;
    if count > line.chars().count() {
        bail!("Column is past the end of the line");
    }
    Ok(line.chars().take(count).map(char::len_utf16).sum())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn framed_messages_round_trip_with_byte_lengths() {
        let message = json!({"jsonrpc": "2.0", "id": 1, "result": "🔍"});
        let mut bytes = Vec::new();
        write_message(&mut bytes, &message).await.unwrap();
        write_message(&mut bytes, &message).await.unwrap();
        let mut reader = bytes.as_slice();
        assert_eq!(read_message(&mut reader).await.unwrap(), message);
        assert_eq!(read_message(&mut reader).await.unwrap(), message);
        assert!(reader.is_empty());
    }

    #[tokio::test]
    async fn rejects_invalid_lengths_without_reading_a_large_body() {
        let wire = format!("Content-Length: {}\r\n\r\n", MAX_MESSAGE + 1);
        assert!(
            read_message(&mut wire.as_bytes())
                .await
                .unwrap_err()
                .to_string()
                .contains("exceeds")
        );
        let mut duplicate = &b"Content-Length: 1\r\nContent-Length: 2\r\n\r\n{}"[..];
        assert!(
            read_message(&mut duplicate)
                .await
                .unwrap_err()
                .to_string()
                .contains("duplicate")
        );
    }

    #[test]
    fn converts_user_column_through_surrogate_pairs() {
        assert_eq!(utf16_column("a🔍b", 3).unwrap(), 3);
        assert_eq!(utf16_column("a🔍b", 4).unwrap(), 4);
        assert!(utf16_column("a", 3).is_err());
    }


    #[tokio::test]
    async fn framed_reader_handles_fragmented_transport_and_truncated_body() {
        use tokio::io::duplex;

        let message = json!({"jsonrpc": "2.0", "id": 1, "result": "fußääö"});
        let body = serde_json::to_vec(&message).unwrap();
        let mut frame = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
        frame.extend_from_slice(&body);

        let truncated_header = format!("Content-Length: {}\r\n\r\n", body.len() + 5);

        let (mut writer, mut reader) = duplex(4);
        let writer_task = tokio::spawn(async move {
            for chunk in frame.chunks(2) {
                writer.write_all(chunk).await.unwrap();
            }
            for chunk in truncated_header.as_bytes().chunks(2) {
                writer.write_all(chunk).await.unwrap();
            }
            writer.write_all(&body[..body.len() / 2]).await.unwrap();
            drop(writer);
        });

        let timeout = std::time::Duration::from_secs(10);
        let first = tokio::time::timeout(timeout, read_message(&mut reader))
            .await
            .expect("first frame read must not hang")
            .unwrap();
        assert_eq!(first, message);

        let result = tokio::time::timeout(timeout, read_message(&mut reader))
            .await
            .expect("truncated frame read must not hang");
        let err = result.unwrap_err();
        assert!(
            err.to_string().contains("Incomplete"),
            "expected Incomplete language server response, got: {err}"
        );

        writer_task.await.unwrap();
    }

    #[tokio::test]
    async fn rpc_request_skips_notifications_answers_server_request_and_matches_id() {
        use tokio::io::duplex;

        let (client_end, mut server) = duplex(4);
        let (mut reader, mut writer) = tokio::io::split(client_end);

        let server_task = tokio::spawn(async move {
            let request = read_message(&mut server).await.unwrap();
            assert_eq!(
                request,
                json!({"jsonrpc": "2.0", "id": 42, "method": "test/method", "params": {"a": 1}})
            );

            let notification = json!({"jsonrpc": "2.0", "method": "window/logMessage", "params": {"logLevel": "info"}});
            write_message(&mut server, &notification).await.unwrap();

            let ask = json!({"jsonrpc": "2.0", "id": 7, "method": "workspace/symbol", "params": {"id": "foo"}});
            write_message(&mut server, &ask).await.unwrap();

            let reply = read_message(&mut server).await.unwrap();
            assert_eq!(reply["id"], 7);
            assert_eq!(reply["error"]["code"], -32601);

            let response = json!({"jsonrpc": "2.0", "id": 42, "result": {"marker": "ok"}});
            write_message(&mut server, &response).await.unwrap();
            drop(server);
        });

        let result = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            rpc_request(&mut reader, &mut writer, 42, "test/method", json!({"a": 1})),
        )
        .await
        .expect("rpc_request must not hang")
        .unwrap();
        assert_eq!(result, json!({"marker": "ok"}));

        tokio::time::timeout(std::time::Duration::from_secs(10), server_task)
            .await
            .expect("server task must not hang")
            .unwrap();
    }
}
