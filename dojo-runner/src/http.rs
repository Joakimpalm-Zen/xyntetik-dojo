//! A small HTTP/1.1 client for a server on this machine: one request, one whole answer.
//!
//! Three things it has to get right, each with a test. A header line or a chunk size can arrive in parts.
//! A host name that begins with "127." is not loopback for that. And an answer is bounded in its size and
//! in its whole time, also when a byte comes now and then.
use crate::limits::BODY_MAX;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::time::{Duration, Instant};

const LINE_MAX: u64 = 65_536;

#[derive(Debug)]
pub enum HttpError {
    /// Nothing accepts a connection there.
    Connect(io::Error),
    /// The connection failed, or the time was up.
    Io(io::Error),
    /// Something answered, and it was not HTTP.
    Malformed(String),
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HttpError::Connect(e) => write!(f, "cannot connect: {e}"),
            HttpError::Io(e) => write!(f, "{e}"),
            HttpError::Malformed(m) => write!(f, "not HTTP: {m}"),
        }
    }
}

impl From<io::Error> for HttpError {
    fn from(e: io::Error) -> Self {
        HttpError::Io(e)
    }
}

#[derive(Debug)]
pub struct Response {
    pub status: u16,
    pub body: Vec<u8>,
}

/// A connection whose every read and write ends at one moment.
struct Timed {
    stream: TcpStream,
    until: Instant,
}

impl Timed {
    fn left(&self) -> io::Result<Duration> {
        match self.until.checked_duration_since(Instant::now()) {
            Some(d) if !d.is_zero() => Ok(d),
            _ => Err(io::Error::new(io::ErrorKind::TimedOut, "no complete answer in time")),
        }
    }
}

impl Read for Timed {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.stream.set_read_timeout(Some(self.left()?))?;
        self.stream.read(buf).map_err(|e| match e.kind() {
            io::ErrorKind::WouldBlock => io::Error::new(io::ErrorKind::TimedOut, "no complete answer in time"),
            _ => e,
        })
    }
}

/// The address of a loopback host: `localhost`, 127.0.0.0/8 or ::1, and nothing that needs a lookup.
pub fn loopback(host: &str) -> Option<IpAddr> {
    let bare = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')).unwrap_or(host);
    if bare.eq_ignore_ascii_case("localhost") {
        return Some(IpAddr::V4(Ipv4Addr::LOCALHOST));
    }
    bare.parse::<IpAddr>().ok().filter(IpAddr::is_loopback)
}

/// Send one request and read the whole answer within `timeout`.
pub fn request(addr: SocketAddr, method: &str, path: &str, timeout: Duration) -> Result<Response, HttpError> {
    let until = Instant::now() + timeout;
    let stream = TcpStream::connect_timeout(&addr, timeout).map_err(HttpError::Connect)?;
    stream.set_write_timeout(Some(timeout))?;
    let mut timed = Timed { stream, until };
    timed.stream.write_all(
        format!("{method} {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nAccept: */*\r\nContent-Length: 0\r\n\r\n").as_bytes(),
    )?;
    let mut reader = BufReader::new(timed);
    let status_line = line(&mut reader)?;
    let mut parts = status_line.splitn(3, ' ');
    if !parts.next().unwrap_or("").starts_with("HTTP/1.") {
        return Err(HttpError::Malformed("no status line".into()));
    }
    let status = parts.next().and_then(|s| s.parse().ok()).ok_or_else(|| HttpError::Malformed("no status".into()))?;
    let (mut length, mut chunked) = (None, false);
    loop {
        let header = line(&mut reader)?;
        if header.is_empty() {
            break;
        }
        let Some((name, value)) = header.split_once(':') else { continue };
        if name.trim().eq_ignore_ascii_case("content-length") {
            let digits = value.trim();
            let n = digits.parse::<usize>().map_err(|_| HttpError::Malformed("invalid Content-Length".into()))?;
            if !digits.bytes().all(|b| b.is_ascii_digit()) || length.is_some_and(|prior| prior != n) {
                return Err(HttpError::Malformed("invalid Content-Length".into()));
            }
            length = Some(n);
        } else if name.trim().eq_ignore_ascii_case("transfer-encoding") {
            chunked = value.to_ascii_lowercase().contains("chunked");
        }
    }
    let mut body = Vec::new();
    if chunked {
        loop {
            let size = line(&mut reader)?;
            let size = usize::from_str_radix(size.split(';').next().unwrap_or("").trim(), 16)
                .map_err(|_| HttpError::Malformed("bad chunk size".into()))?;
            if size == 0 {
                break;
            }
            take(&mut reader, size, &mut body)?;
            line(&mut reader)?;
        }
    } else if let Some(n) = length {
        take(&mut reader, n, &mut body)?;
    } else {
        reader.take(BODY_MAX as u64 + 1).read_to_end(&mut body)?;
        fits(body.len())?;
    }
    Ok(Response { status, body })
}

fn fits(n: usize) -> Result<(), HttpError> {
    if n > BODY_MAX { Err(HttpError::Malformed("the answer is too large".into())) } else { Ok(()) }
}

fn take(reader: &mut impl BufRead, n: usize, body: &mut Vec<u8>) -> Result<(), HttpError> {
    fits(n.saturating_add(body.len()))?;
    let at = body.len();
    body.resize(at + n, 0);
    Ok(reader.read_exact(&mut body[at..])?)
}

/// One line without its end. It may be 64 KiB long. A connection that ends before the line does is a failed
/// connection and no answer: the server went away.
fn line(reader: &mut impl BufRead) -> Result<String, HttpError> {
    let mut raw = Vec::new();
    reader.by_ref().take(LINE_MAX).read_until(b'\n', &mut raw)?;
    if raw.last() != Some(&b'\n') {
        return Err(if raw.len() as u64 == LINE_MAX {
            HttpError::Malformed("a line is too long".into())
        } else {
            HttpError::Io(io::Error::new(io::ErrorKind::UnexpectedEof, "the connection ended inside a line"))
        });
    }
    raw.pop();
    if raw.last() == Some(&b'\r') {
        raw.pop();
    }
    Ok(String::from_utf8_lossy(&raw).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    /// A server that sends these parts with a pause between them, once.
    fn serve(parts: Vec<Vec<u8>>, pause: Duration) -> SocketAddr {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut seen = Vec::new();
            let mut b = [0; 1024];
            while !seen.ends_with(b"\r\n\r\n") {
                let n = s.read(&mut b).unwrap();
                seen.extend_from_slice(&b[..n]);
            }
            for p in parts {
                if s.write_all(&p).is_err() {
                    return;
                }
                std::thread::sleep(pause);
            }
        });
        addr
    }

    #[test]
    fn a_header_and_a_chunk_size_may_arrive_in_parts() {
        let slow = Duration::from_millis(250);
        let a = serve(vec![b"HTTP/1.1 200 OK\r\nContent-Le".to_vec(), b"ngth: 5\r\n\r\nhel".to_vec(), b"loXX".to_vec()], slow);
        let r = request(a, "GET", "/", Duration::from_secs(5)).unwrap();
        assert_eq!((r.status, r.body.as_slice()), (200, b"hello".as_slice()));
        let a = serve(
            vec![b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1".to_vec(), b"0\r\n0123456789abcdef\r\n0\r\n\r\n".to_vec()],
            slow,
        );
        assert_eq!(request(a, "GET", "/", Duration::from_secs(5)).unwrap().body, b"0123456789abcdef");
    }

    #[test]
    fn bad_lengths_are_not_close_delimited() {
        for length in ["1x", "+1", "1\r\nContent-Length: 2"] {
            let raw = format!("HTTP/1.1 200 OK\r\nContent-Length: {length}\r\n\r\nok");
            let a = serve(vec![raw.into_bytes()], Duration::ZERO);
            assert!(matches!(request(a, "GET", "/", Duration::from_secs(2)), Err(HttpError::Malformed(_))));
        }
    }

    #[test]
    fn a_server_that_drips_is_given_up_in_time() {
        let a = serve(vec![b"x".to_vec(); 200], Duration::from_millis(50));
        let t = Instant::now();
        assert!(matches!(request(a, "GET", "/", Duration::from_millis(400)), Err(HttpError::Io(_))));
        assert!(t.elapsed() < Duration::from_secs(2), "{:?}", t.elapsed());
    }

    #[test]
    fn too_large_an_answer_is_refused_before_it_is_read() {
        let a = serve(vec![b"HTTP/1.1 200 OK\r\nContent-Length: 99999999999\r\n\r\n".to_vec()], Duration::ZERO);
        assert!(matches!(request(a, "GET", "/", Duration::from_secs(2)), Err(HttpError::Malformed(_))));
    }

    #[test]
    fn only_this_machine_is_loopback() {
        for h in ["localhost", "127.0.0.1", "127.8.9.1", "::1", "[::1]"] {
            assert!(loopback(h).is_some(), "{h}");
        }
        for h in ["127.example.com", "example.com", "0.0.0.0", "192.0.2.1", ""] {
            assert!(loopback(h).is_none(), "{h}");
        }
    }
}
