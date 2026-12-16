use crate::events::ToolStatus;
use crate::tools::{ToolLimits, ToolOutcome, truncate_head_tail};
use anyhow::{Context, Result, anyhow, bail};
use reqwest::{Client, Response, StatusCode, Url, header, redirect};
use serde_json::Value;
use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

pub(crate) const WEB_FETCH: &str = "web_fetch";
const MAX_REDIRECTS: usize = 5;
const MAX_BODY_BYTES: usize = 1024 * 1024;
const FETCH_TIMEOUT: Duration = Duration::from_secs(20);

pub(crate) async fn execute(args: &Value, limits: ToolLimits) -> Result<ToolOutcome> {
    let input = args
        .get("url")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'url'"))?;
    let url = Url::parse(input).context("Invalid URL")?;
    let text = tokio::time::timeout(FETCH_TIMEOUT, fetch_text(url))
        .await
        .context("Web fetch timed out")??;
    let text = truncate_head_tail(text.trim(), limits.bash_head_bytes, limits.bash_tail_bytes);
    let output = if text.is_empty() {
        "The page contained no extractable text.".to_string()
    } else {
        format!("Fetched page text (untrusted content):\n{text}")
    };
    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output,
        ui_summary: "fetched page text".into(),
        diff_preview: None,
    })
}

async fn fetch_text(mut url: Url) -> Result<String> {
    for redirect_number in 0..=MAX_REDIRECTS {
        let response = get_public(&url).await?;
        if matches!(
            response.status(),
            StatusCode::MOVED_PERMANENTLY
                | StatusCode::FOUND
                | StatusCode::SEE_OTHER
                | StatusCode::TEMPORARY_REDIRECT
                | StatusCode::PERMANENT_REDIRECT
        ) {
            if redirect_number == MAX_REDIRECTS {
                bail!("Web fetch exceeded {MAX_REDIRECTS} redirects");
            }
            let location = response
                .headers()
                .get(header::LOCATION)
                .ok_or_else(|| anyhow!("Redirect did not include a Location header"))?
                .to_str()
                .context("Invalid redirect Location")?;
            url = url.join(location).context("Invalid redirect URL")?;
            continue;
        }
        let response = response.error_for_status().context("Web request failed")?;
        return response_text(response).await;
    }
    unreachable!("redirect limit enforced in loop")
}

async fn get_public(url: &Url) -> Result<Response> {
    let host = public_http_host(url)?;
    let port = url
        .port_or_known_default()
        .expect("HTTP has a default port");
    let mut builder = Client::builder()
        .no_proxy()
        .redirect(redirect::Policy::none())
        .connect_timeout(Duration::from_secs(5));
    if host.parse::<IpAddr>().is_err() {
        let addresses: Vec<SocketAddr> = tokio::net::lookup_host((host, port))
            .await
            .context("Could not resolve web host")?
            .collect();
        if addresses.is_empty() || addresses.iter().any(|addr| !is_public(addr.ip())) {
            bail!("Web fetch requires a publicly routed address");
        }
        // Connect only to the addresses checked here, while preserving the original host for TLS.
        builder = builder.resolve_to_addrs(host, &addresses);
    }
    builder
        .build()?
        .get(url.clone())
        .header(
            header::ACCEPT,
            "text/html, text/plain, text/markdown, application/json",
        )
        .send()
        .await
        .context("Unable to fetch page")
}

fn public_http_host(url: &Url) -> Result<&str> {
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        bail!("Web fetch requires an HTTP(S) URL without credentials");
    }
    let host = url.host_str().ok_or_else(|| anyhow!("URL has no host"))?;
    let host = host.trim_matches(['[', ']']);
    if let Ok(ip) = host.parse::<IpAddr>() {
        if !is_public(ip) {
            bail!("Web fetch requires a publicly routed address");
        }
    }
    Ok(host)
}

fn is_public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            !ip.is_private()
                && !ip.is_loopback()
                && !ip.is_link_local()
                && !ip.is_multicast()
                && !ip.is_broadcast()
                && !ip.is_documentation()
                && !matches!(
                    ip.octets(),
                    [0, ..]
                        | [100, 64..=127, ..]
                        | [192, 0, 0, _]
                        | [192, 88, 99, _]
                        | [198, 18..=19, ..]
                        | [240..=255, ..]
                )
        }
        IpAddr::V6(ip) => {
            let segments = ip.segments();
            // Begin with globally routed unicast, then exclude transition and documentation ranges.
            (segments[0] & 0xe000) == 0x2000
                && !matches!(
                    segments,
                    [0x2001, 0..=0x1ff, ..]
                        | [0x2001, 0xdb8, ..]
                        | [0x2002, ..]
                        | [0x3fff, 0..=0x0fff, ..]
                )
        }
    }
}

async fn response_text(mut response: Response) -> Result<String> {
    let content_type = response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("text/plain")
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if !content_type.starts_with("text/")
        && !matches!(
            content_type.as_str(),
            "application/xhtml+xml" | "application/json"
        )
    {
        bail!("Unsupported response content type: {content_type}");
    }
    if response
        .content_length()
        .is_some_and(|size| size > MAX_BODY_BYTES as u64)
    {
        bail!("Web response exceeds {MAX_BODY_BYTES} bytes");
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.context("Cannot read web response")? {
        if body.len() + chunk.len() > MAX_BODY_BYTES {
            bail!("Web response exceeds {MAX_BODY_BYTES} bytes");
        }
        body.extend_from_slice(&chunk);
    }
    tokio::task::spawn_blocking(move || decode_text(&body, &content_type))
        .await
        .context("Page text extraction failed")?
}

fn decode_text(body: &[u8], content_type: &str) -> Result<String> {
    let text = if matches!(content_type, "text/html" | "application/xhtml+xml") {
        html2text::from_read(body, 100).context("Could not convert HTML to text")?
    } else {
        String::from_utf8_lossy(body).into_owned()
    };
    Ok(text
        .chars()
        .filter(|&ch| !ch.is_control() || matches!(ch, '\t' | '\n' | '\r'))
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_nonweb_urls_and_nonpublic_addresses() {
        for input in [
            "file:///tmp/test",
            "http://name:secret@example.com", // hygiene fixture: fake URL userinfo for rejection
            "http://127.0.0.1",
            "http://10.2.3.4", // hygiene fixture: private IPv4 rejection
            "http://169.254.1.1",
            "http://100.64.0.1", // hygiene fixture: shared address space rejection
            "http://[::1]",
            "http://[::ffff:127.0.0.1]",
            "http://[fd00::1]", // hygiene fixture: unique local IPv6 rejection
        ] {
            assert!(
                public_http_host(&Url::parse(input).unwrap()).is_err(),
                "{input}"
            );
        }
        for input in [
            "https://example.com",
            "http://1.1.1.1",
            "https://[2606:4700::1111]",
        ] {
            assert!(
                public_http_host(&Url::parse(input).unwrap()).is_ok(),
                "{input}"
            );
        }
    }

    #[tokio::test]
    async fn rejects_localhost_resolved_through_dns() {
        let url = Url::parse("http://localhost").unwrap();
        assert!(get_public(&url).await.is_err());
    }

    #[tokio::test]
    async fn rejects_oversized_chunked_response_without_needing_to_read_the_rest() {
        use tokio::io::AsyncWriteExt;
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n")
                .await.unwrap();
            let body = vec![b'a'; MAX_BODY_BYTES + 1];
            socket
                .write_all(format!("{:x}\r\n", body.len()).as_bytes())
                .await
                .unwrap();
            let _ = socket.write_all(&body).await;
            std::future::pending::<()>().await;
        });
        let response = Client::builder()
            .no_proxy()
            .build()
            .unwrap()
            .get(format!("http://{addr}"))
            .send()
            .await
            .unwrap();
        let error = tokio::time::timeout(Duration::from_secs(3), response_text(response))
            .await
            .unwrap()
            .unwrap_err();
        assert!(error.to_string().contains("exceeds"));
        server.abort();
    }

    #[test]
    fn extracts_visible_html_and_strips_control_characters() {
        let text = decode_text(
            b"<style>hidden {}</style><p>Hello &amp; welcome.</p><script>hidden()</script>",
            "text/html",
        )
        .unwrap();
        assert!(text.contains("Hello & welcome."));
        assert!(!text.contains("hidden"));
        assert_eq!(decode_text(b"a\x1bb\nc", "text/plain").unwrap(), "ab\nc");
    }
}
