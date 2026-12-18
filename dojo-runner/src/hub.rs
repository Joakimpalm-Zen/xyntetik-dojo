//! The Hub, as far as a fit before a download needs it: which files a repository has, which of
//! them a name such as `owner/repo:TAG` means, and the first bytes of each.
//!
//! Nothing here downloads a model. The most that is read of a file is what the caller asks for, whatever the
//! server sends: it may give no length, or ignore the range and send the whole file.
//!
//! Which file a name means is Runner's rule (its file choice in `hfhub.c`), repeated here case for case,
//! since the fit has to look at the file that a later `--pull` of the same name fetches.
//!
//! A file's name comes from the repository and is data. One that could lead out of a folder is refused whole,
//! as Runner refuses it, and what is kept here is kept under its last part alone.
//!
//! `HF_TOKEN` goes to the Hub and to no other address. A redirect to another address is followed without it.
use crate::contract::{ApiError, Code};
use crate::setup::Env;
use serde::Deserialize;
use std::ffi::OsStr;
use std::io::{Read, Seek, SeekFrom, Write};
use std::sync::mpsc::{RecvTimeoutError, sync_channel};
use std::time::Duration;

/// Where the repositories are. A test names a stand-in on this machine.
#[derive(Debug, Clone)]
pub struct Hub {
    pub base: String,
}

impl Hub {
    pub fn real() -> Self {
        Self { base: "https://huggingface.co".into() }
    }
}

/// Why an answer is not whole, in the words of the contract.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Missing {
    pub code: &'static str,
    pub message: String,
    /// Which part of a split model, counted from 1.
    pub part: Option<u64>,
}

impl Missing {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), part: None }
    }
}

/// Why a request ended without what was asked for.
#[derive(Debug)]
pub enum Stop {
    /// Whoever asked has gone.
    Cancelled,
    /// Something is missing, and the question can be asked again.
    Missing(Missing),
    /// The other side did what this program does not take, such as another range than the one asked for.
    Failed(ApiError),
}

impl From<Missing> for Stop {
    fn from(m: Missing) -> Self {
        Stop::Missing(m)
    }
}

/// How many redirects are followed for one request.
const REDIRECTS: usize = 5;
/// The longest name of a file that is kept here.
const NAME_MAX: usize = 200;

// ------------------------------------------------------------------- names

/// `owner/repo` or `owner/repo:TAG`, as Runner's `-hf` and `--pull` take it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spec {
    pub repo: String,
    pub tag: Option<String>,
}

impl Spec {
    /// The spelling Runner takes.
    pub fn target(&self) -> String {
        match &self.tag {
            Some(t) => format!("{}:{t}", self.repo),
            None => self.repo.clone(),
        }
    }
}

/// What the Hub allows in a name: letters, digits, `-`, `_` and `.`, and neither `.` nor `..`. The id goes into
/// an address and a tag onto Runner's command line, so nothing else is taken.
fn safe_segment(s: &str) -> bool {
    !s.is_empty() && s != "." && s != ".." && s.len() <= 96 && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

pub fn parse_spec(model: &str) -> Result<Spec, ApiError> {
    let refuse = || {
        ApiError::new(Code::InvalidRequest, "a model is named as owner/repo or owner/repo:TAG, with letters, digits, '-', '_' and '.'")
            .with("field", "model")
    };
    let (repo, tag) = match model.split_once(':') {
        Some((r, t)) => (r, Some(t)),
        None => (model, None),
    };
    let (owner, name) = repo.split_once('/').ok_or_else(refuse)?;
    if !safe_segment(owner) || !safe_segment(name) || tag.is_some_and(|t| !safe_segment(t) || t.starts_with('-')) {
        return Err(refuse());
    }
    Ok(Spec { repo: repo.into(), tag: tag.map(str::to_owned) })
}

fn base_name(name: &str) -> &str {
    name.rsplit('/').next().unwrap_or(name)
}

fn ends_with_ci(s: &str, suffix: &str) -> bool {
    s.len() >= suffix.len() && s.as_bytes()[s.len() - suffix.len()..].eq_ignore_ascii_case(suffix.as_bytes())
}

/// `<prefix>-NNNNN-of-MMMMM.gguf`: the part, counted from 1, how many there are, and the length of the prefix.
fn part_suffix(base: &str) -> Option<(u32, u32, usize)> {
    const TAIL: usize = "-00000-of-00000.gguf".len();
    let b = base.as_bytes();
    if b.len() < TAIL + 1 {
        return None;
    }
    let at = b.len() - TAIL;
    let p = &b[at..];
    let digits = |r: std::ops::Range<usize>| p[r].iter().all(u8::is_ascii_digit);
    if p[0] != b'-' || &p[6..10] != b"-of-" || !p[15..].eq_ignore_ascii_case(b".gguf") || !digits(1..6) || !digits(10..15) {
        return None;
    }
    let number = |r: std::ops::Range<usize>| std::str::from_utf8(&p[r]).ok()?.parse::<u32>().ok();
    let (part, count) = (number(1..6)?, number(10..15)?);
    (count > 0 && part >= 1 && part <= count).then_some((part, count, at))
}

/// A file that a name can mean: a `.gguf` that is no vision projector, and of a split one its first part.
fn is_candidate(name: &str) -> bool {
    let base = base_name(name);
    if !ends_with_ci(base, ".gguf") || base.as_bytes().get(..6).is_some_and(|p| p.eq_ignore_ascii_case(b"mmproj")) {
        return false;
    }
    part_suffix(base).is_none_or(|(part, ..)| part == 1)
}

/// The base name without `.gguf` and without what says which part it is.
fn stem_of(name: &str) -> &str {
    let base = base_name(name);
    match part_suffix(base) {
        Some((_, _, prefix)) => &base[..prefix],
        None if ends_with_ci(base, ".gguf") => &base[..base.len() - 5],
        None => base,
    }
}

/// `tag` as a whole word of `stem`: between the ends of the name, `-`, `_` and `.`. Case does not count.
fn tag_matches(stem: &str, tag: &str) -> bool {
    let (s, t) = (stem.as_bytes(), tag.as_bytes());
    let edge = |b: Option<&u8>| b.is_none_or(|b| b"-_.".contains(b));
    if t.is_empty() {
        return true;
    }
    (0..s.len()).any(|i| {
        (i == 0 || edge(s.get(i - 1))) && s.len() >= i + t.len() && s[i..i + t.len()].eq_ignore_ascii_case(t) && edge(s.get(i + t.len()))
    })
}

/// A repository's file name that can be kept and asked for. One with a `..` part, an absolute path, a drive
/// letter, a backslash or a control character is refused whole and never repaired.
pub fn safe_rfilename(rf: &str) -> bool {
    !rf.is_empty()
        && !rf.starts_with(['/', '\\'])
        && rf.bytes().all(|c| c >= 0x20 && c != 0x7f && c != b'\\' && c != b':')
        && rf.split('/').all(|part| !part.is_empty() && part != "." && part != "..")
}

/// The name a part is kept under here: its last part alone, and only a plain name that ends in `.gguf`.
pub fn local_name(rfilename: &str) -> Option<&str> {
    let base = base_name(rfilename);
    let plain = base.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b));
    (safe_rfilename(rfilename) && plain && !base.starts_with(['-', '.']) && base.len() <= NAME_MAX && ends_with_ci(base, ".gguf"))
        .then_some(base)
}

fn candidates(names: &[String]) -> String {
    let all: Vec<&str> = names.iter().filter(|n| is_candidate(n)).map(|n| base_name(n)).collect();
    let more = if all.len() > 8 { ", ..." } else { "" };
    format!("{}{more}", all.iter().take(8).copied().collect::<Vec<_>>().join(", "))
}

/// The files that `tag` means among a repository's: one file, or every part of a split one in their order.
///
/// A name that means none, or more than one, is `not_found`, with the files to choose from. A split file whose
/// list lacks a part is `missing_part`.
pub fn select(names: &[String], tag: Option<&str>) -> Result<Vec<String>, Missing> {
    let tag = tag.unwrap_or("");
    if let Some(bad) = names.iter().find(|n| !safe_rfilename(n)) {
        let shown: String = bad.chars().filter(|c| !c.is_control()).take(80).collect();
        return Err(Missing::new(
            "not_found",
            format!("the repository lists a file name that is not taken, so nothing of it is fetched: {shown}"),
        ));
    }
    let all: Vec<&String> = names.iter().filter(|n| is_candidate(n)).collect();
    let fitting: Vec<&String> = all.iter().copied().filter(|n| tag_matches(stem_of(n), tag)).collect();
    let first = match (all.len(), fitting.len()) {
        (0, _) => return Err(Missing::new("not_found", "no GGUF file in the repository")),
        (_, 1) => fitting[0],
        (_, 0) => {
            return Err(Missing::new("not_found", format!("no GGUF file matches tag {tag}; the repository has: {}", candidates(names))));
        }
        (_, n) => {
            let which = if tag.is_empty() { "in the repository" } else { "match the tag" };
            return Err(Missing::new(
                "not_found",
                format!("{n} GGUF files {which}; choose one with REPO:TAG, from: {}", candidates(names)),
            ));
        }
    };
    let base_at = first.len() - base_name(first).len();
    let Some((_, count, prefix)) = part_suffix(base_name(first)) else { return Ok(vec![first.clone()]) };
    let mut parts = vec![];
    for part in 1..=count {
        // The same name with another number, and with the ending as the first part spells it.
        let name = format!("{}-{part:05}-of-{count:05}{}", &first[..base_at + prefix], &first[first.len() - 5..]);
        if !names.contains(&name) {
            let mut m = Missing::new("missing_part", format!("the repository's list has no {}", base_name(&name)));
            m.part = Some(part.into());
            return Err(m);
        }
        parts.push(name);
    }
    Ok(parts)
}

// --------------------------------------------------------------- transport

/// An address's scheme, host and port, and nothing else: no user, no path, no query, no fragment. This is what
/// is shown of an address, and what tells the Hub from another place. The authority ends at the first `/`, `?`
/// or `#`, and the host is what follows its last `@`, as a client reads it.
fn origin(url: &str) -> String {
    let (scheme, rest) = url.split_once("://").unwrap_or(("", url));
    let authority = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h).to_ascii_lowercase();
    if scheme.is_empty() { host } else { format!("{}://{host}", scheme.to_ascii_lowercase()) }
}

/// Where a redirect leads, if it is followed: an `http` or `https` address, or a path on the same origin. One
/// with a user in it, a backslash, a space or a control character is not: what a client makes of those can
/// differ from what [`origin`] makes of them, and the token goes by that.
fn followed(at: &str, to: &str) -> Option<String> {
    if !to.bytes().all(|b| b.is_ascii_graphic() && b != b'\\') {
        return None;
    }
    let next = if to.starts_with("https://") || to.starts_with("http://") {
        to.to_owned()
    } else if to.starts_with('/') && !to.starts_with("//") {
        format!("{}{to}", origin(at))
    } else {
        return None;
    };
    let rest = &next[next.find("://")? + 3..];
    let authority = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
    (!authority.is_empty() && !authority.contains('@')).then_some(next)
}

/// What went wrong on the way, in this program's words. The library's own text can carry the address that was
/// asked, and with it a signed query, so it is never shown.
fn transport(e: &ureq::Error) -> &'static str {
    use ureq::Error as E;
    match e {
        E::Timeout(_) | E::BodyStalled => "it went silent",
        E::HostNotFound => "its name is not known",
        E::ConnectionFailed => "it could not be reached",
        E::Io(io) => broken(io),
        E::RequireHttpsOnly(_) | E::TlsRequired => "it is not an https address",
        E::Tls(_) | E::Rustls(_) => "its certificate or encryption was not accepted",
        E::BadUri(_) | E::Http(_) => "its address is not one this program takes",
        E::InvalidProxyUrl | E::ConnectProxyFailed(_) => "the proxy did not take the request",
        E::LargeResponseHeader(..) => "the head of its answer is too long",
        E::Protocol(_) => "its answer is not HTTP that this program reads",
        _ => "the request failed",
    }
}

fn broken(e: &std::io::Error) -> &'static str {
    use std::io::ErrorKind as K;
    match e.kind() {
        K::TimedOut | K::WouldBlock => "it went silent",
        K::ConnectionRefused => "it refused the connection",
        K::ConnectionReset | K::ConnectionAborted | K::BrokenPipe | K::UnexpectedEof => "the connection broke",
        _ => "the connection failed",
    }
}

/// The token for the Hub, if the user's shell has one that can stand in a header.
fn token(env: &Env) -> Option<String> {
    let t = env.get(OsStr::new("HF_TOKEN"))?.to_str()?;
    (!t.is_empty() && t.bytes().all(|b| b.is_ascii_graphic())).then(|| t.to_owned())
}

fn agent(hub: &Hub, env: &Env, stall: Duration) -> ureq::Agent {
    ureq::Agent::config_builder()
        .https_only(hub.base.starts_with("https://"))
        .tls_config(ureq::tls::TlsConfig::builder().root_certs(ureq::tls::RootCerts::PlatformVerifier).build())
        .proxy(crate::releases::proxy(env))
        // Followed by hand, one at a time: where a redirect leads decides what is sent along.
        .max_redirects(0)
        .max_redirects_will_error(false)
        .http_status_as_error(false)
        .timeout_resolve(Some(stall))
        .timeout_connect(Some(stall))
        .timeout_recv_response(Some(stall))
        .timeout_per_read(Some(stall))
        .user_agent("dojo-runner")
        .build()
        .into()
}

/// What an answer says before its body.
#[derive(Debug, Clone, Default)]
pub struct Head {
    status: u16,
    location: Option<String>,
    content_range: Option<String>,
}

enum Piece {
    Head(Head),
    Bytes(Vec<u8>),
    End,
    Failed(&'static str),
}

/// Told an answer's head, and then each piece of its body in order. Says whether it wants more.
type Body<'a> = dyn FnMut(&Head, &[u8]) -> Result<bool, Stop> + 'a;

/// Only the address's origin is shown: one that a redirect leads to may carry a signature in its query. `why`
/// is this program's own words, never the library's.
fn unreachable(url: &str, why: &'static str) -> Stop {
    Stop::Missing(Missing::new("no_network", format!("{}: {why}", origin(url))))
}

/// One request, without following anything. A body is read only for 200 and 206, and only for as long as
/// `body` wants more. The connection has a thread of its own, so that a cancel does not wait for a silent
/// server. Returns the head, and whether the body had ended by itself.
fn once(
    agent: ureq::Agent,
    url: &str,
    headers: Vec<(&'static str, String)>,
    cancel: &dyn Fn() -> bool,
    body: &mut Body,
) -> Result<(Head, bool), Stop> {
    let (tx, rx) = sync_channel(8);
    let at = url.to_string();
    std::thread::spawn(move || {
        let mut request = agent.get(&at);
        for (name, value) in headers {
            request = request.header(name, value);
        }
        let response = match request.call() {
            Ok(r) => r,
            Err(e) => return drop(tx.send(Piece::Failed(transport(&e)))),
        };
        let text = |name: &str| response.headers().get(name).and_then(|v| v.to_str().ok()).map(str::to_owned);
        let head = Head { status: response.status().as_u16(), location: text("location"), content_range: text("content-range") };
        let has_body = matches!(head.status, 200 | 206);
        if tx.send(Piece::Head(head)).is_err() || !has_body {
            return drop(tx.send(Piece::End));
        }
        let mut reader = response.into_body().into_reader();
        let mut buf = vec![0; 64 << 10];
        loop {
            let piece = match reader.read(&mut buf) {
                Ok(0) => Piece::End,
                Ok(n) => Piece::Bytes(buf[..n].to_vec()),
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => Piece::Failed(broken(&e)),
            };
            let last = !matches!(piece, Piece::Bytes(_));
            // Once enough has come, or the question was taken back, nobody listens any more.
            if tx.send(piece).is_err() || last {
                return;
            }
        }
    });
    let mut head = Head::default();
    loop {
        if cancel() {
            return Err(Stop::Cancelled);
        }
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(Piece::Head(h)) => head = h,
            Ok(Piece::Bytes(b)) => {
                if !body(&head, &b)? {
                    return Ok((head, false));
                }
            }
            Ok(Piece::End) => return Ok((head, true)),
            Ok(Piece::Failed(why)) => return Err(unreachable(url, why)),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return Err(unreachable(url, "the connection's thread ended")),
        }
    }
}

/// A request to the Hub, with its redirects. The token goes along only while the address is the Hub's own.
#[allow(clippy::too_many_arguments)]
fn get(
    hub: &Hub,
    env: &Env,
    stall: Duration,
    url: &str,
    range: Option<(u64, u64)>,
    cancel: &dyn Fn() -> bool,
    body: &mut Body,
) -> Result<(Head, bool), Stop> {
    let (home, secret) = (origin(&hub.base), token(env));
    let mut at = url.to_string();
    for _ in 0..=REDIRECTS {
        let mut headers = vec![];
        if let Some((from, to)) = range {
            headers.push(("range", format!("bytes={from}-{}", to - 1)));
        }
        if let Some(t) = secret.as_ref().filter(|_| origin(&at) == home) {
            headers.push(("authorization", format!("Bearer {t}")));
        }
        let (head, ended) = once(agent(hub, env, stall), &at, headers, cancel, body)?;
        if !matches!(head.status, 301 | 302 | 303 | 307 | 308) {
            return Ok((head, ended));
        }
        at = match head.location.as_deref().and_then(|to| followed(&at, to)) {
            Some(next) => next,
            None => return Err(unreachable(&at, "it redirects to an address this program does not follow")),
        };
    }
    Err(unreachable(url, "it redirects too many times"))
}

/// What an answer's status means for whoever asked, when it is not the file.
fn refused(status: u16, what: &str) -> Stop {
    Stop::Missing(match status {
        401 | 403 => Missing::new(
            "access_denied",
            format!("the Hub does not give {what} to this user. A gated or private repository needs HF_TOKEN in the shell's environment"),
        ),
        404 => Missing::new("not_found", format!("the Hub has no {what}")),
        other => Missing::new("no_network", format!("the Hub answered {other} for {what}")),
    })
}

// ------------------------------------------------------------------ the list

#[derive(Deserialize)]
struct Model {
    #[serde(default)]
    sha: Option<String>,
    #[serde(default)]
    siblings: Vec<Sibling>,
}

#[derive(Deserialize)]
struct Sibling {
    rfilename: String,
    #[serde(default)]
    size: Option<u64>,
    #[serde(default)]
    lfs: Option<Lfs>,
}

#[derive(Deserialize)]
struct Lfs {
    #[serde(default)]
    sha256: Option<String>,
}

/// One file as the Hub lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Listed {
    pub name: String,
    pub size: Option<u64>,
    /// Its digest, where the Hub keeps the file in LFS: 64 lowercase hex.
    pub sha256: Option<String>,
}

/// A repository's files at one revision, with the size and digest of each where the Hub says them.
#[derive(Debug, Clone)]
pub struct Listing {
    pub revision: String,
    pub files: Vec<Listed>,
}

impl Listing {
    pub fn names(&self) -> Vec<String> {
        self.files.iter().map(|f| f.name.clone()).collect()
    }
    pub fn get(&self, name: &str) -> Option<&Listed> {
        self.files.iter().find(|f| f.name == name)
    }
    pub fn size_of(&self, name: &str) -> Option<u64> {
        self.get(name)?.size
    }
}

/// A revision as the Hub names one: 40 hex.
pub fn is_revision(s: &str) -> bool {
    s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

/// The origin of an address, for code that shows one: scheme, host and port, and nothing else.
pub fn shown(url: &str) -> String {
    origin(url)
}

/// Ask the Hub which files `repo` has. The revision it names is used for every later request, so that a
/// repository that changes meanwhile is not read half old and half new. No more than `most` bytes are read.
pub fn list(hub: &Hub, env: &Env, stall: Duration, most: usize, repo: &str, cancel: &dyn Fn() -> bool) -> Result<Listing, Stop> {
    let url = format!("{}/api/models/{repo}?blobs=true", hub.base);
    let mut text = vec![];
    let (head, ended) = get(hub, env, stall, &url, None, cancel, &mut |_, b| {
        let take = b.len().min(most - text.len());
        text.extend_from_slice(&b[..take]);
        Ok(text.len() < most)
    })?;
    let what = format!("repository {repo}");
    if head.status != 200 {
        return Err(refused(head.status, &what));
    }
    if !ended {
        return Err(Stop::Missing(Missing::new("not_found", format!("the list of {what} is longer than {most} bytes, and is not read"))));
    }
    let model: Model = serde_json::from_slice(&text)
        .map_err(|_| Stop::Missing(Missing::new("no_network", format!("the Hub's list of {what} cannot be read"))))?;
    let revision = model
        .sha
        .filter(|s| is_revision(s))
        .ok_or_else(|| Stop::Missing(Missing::new("not_found", format!("the Hub's list of {what} names no revision"))))?;
    let digest = |l: Option<Lfs>| {
        l.and_then(|l| l.sha256).map(|d| d.to_ascii_lowercase()).filter(|d| d.len() == 64 && d.bytes().all(|b| b.is_ascii_hexdigit()))
    };
    let files = model.siblings.into_iter().map(|s| Listed { name: s.rfilename, size: s.size, sha256: digest(s.lfs) }).collect();
    Ok(Listing { revision, files })
}

// ----------------------------------------------------------------- a range

/// Everything outside what an address takes as it stands is written as `%XX`. `/` stays between folders.
fn encoded(rfilename: &str) -> String {
    rfilename.bytes().fold(String::new(), |mut out, b| {
        if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
            out.push(b as char);
        } else {
            out += &format!("%{b:02X}");
        }
        out
    })
}

/// `bytes A-B/TOTAL`, or `bytes A-B/*`.
fn content_range(text: &str) -> Option<(u64, u64, Option<u64>)> {
    let (range, total) = text.trim().strip_prefix("bytes ")?.split_once('/')?;
    let (a, b) = range.split_once('-')?;
    let total = if total == "*" { None } else { Some(total.parse().ok()?) };
    Some((a.parse().ok()?, b.parse().ok()?, total))
}

/// What a fetch of a range brought.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fetched {
    /// How many bytes of the file are in the copy now, from its start.
    pub have: u64,
    /// The file is no longer than that.
    pub whole: bool,
}

/// A full disk is something missing, which the user can change. Anything else that goes wrong here is not.
pub(crate) fn kept(e: std::io::Error) -> Stop {
    let why = format!("the fetched header could not be kept: {e}");
    let full = [nix::errno::Errno::ENOSPC, nix::errno::Errno::EDQUOT].iter().any(|n| e.raw_os_error() == Some(*n as i32));
    if full { Stop::Missing(Missing::new("no_space", why)) } else { Stop::Failed(ApiError::new(Code::Internal, why)) }
}

/// Bring the first `to` bytes of one file into `out`, which holds its first `from` bytes already.
///
/// No more than `to` bytes are ever in `out`, whatever the server does:
/// - 206 with the range that was asked for: what is new is added;
/// - 206 with another range: refused;
/// - 200: the server ignored the range and sends the file from its start, so `out` is begun again and reading
///   stops at `to`;
/// - 416: the file has no more than `out` holds.
#[allow(clippy::too_many_arguments)]
pub fn fetch_range(
    hub: &Hub,
    env: &Env,
    stall: Duration,
    repo: &str,
    revision: &str,
    rfilename: &str,
    (from, to): (u64, u64),
    out: &mut std::fs::File,
    cancel: &dyn Fn() -> bool,
) -> Result<Fetched, Stop> {
    let url = format!("{}/{repo}/resolve/{revision}/{}", hub.base, encoded(rfilename));
    let what = format!("file {}", base_name(rfilename));
    let asked = |head: &Head| -> Result<(u64, u64, Option<u64>), Stop> {
        let (a, b, total) = head.content_range.as_deref().and_then(content_range).ok_or_else(|| {
            Stop::Failed(ApiError::new(Code::DownloadFailed, format!("{what}: a part of it came without saying which part")))
        })?;
        if a != from || b < a || b >= to {
            let why = format!("{what}: bytes {from}-{} were asked for and bytes {a}-{b} came", to - 1);
            return Err(Stop::Failed(ApiError::new(Code::DownloadFailed, why)));
        }
        Ok((a, b, total))
    };
    // How much more is taken. Which answer it is shows with its head, before the first byte.
    let (mut left, mut wrote) = (None::<u64>, 0u64);
    let (head, ended) = get(hub, env, stall, &url, Some((from, to)), cancel, &mut |head, bytes| {
        let room = match left {
            Some(n) => n,
            None if head.status == 206 => {
                let (a, b, _) = asked(head)?;
                out.seek(SeekFrom::Start(from)).map_err(kept)?;
                b - a + 1
            }
            None => {
                out.set_len(0).and_then(|_| out.seek(SeekFrom::Start(0))).map_err(kept)?;
                to
            }
        };
        let take = room.min(bytes.len() as u64);
        out.write_all(&bytes[..take as usize]).map_err(kept)?;
        wrote += take;
        left = Some(room - take);
        Ok(room > take)
    })?;
    match head.status {
        206 => {
            let (a, b, total) = asked(&head)?;
            if wrote < b - a + 1 {
                let why = format!("{what}: the connection ended before the part did");
                return Err(Stop::Failed(ApiError::new(Code::DownloadFailed, why).retryable()));
            }
            let have = from + wrote;
            out.set_len(have).map_err(kept)?;
            Ok(Fetched { have, whole: total.is_some_and(|t| have >= t) })
        }
        200 => {
            out.set_len(wrote).map_err(kept)?;
            Ok(Fetched { have: wrote, whole: ended })
        }
        416 => Ok(Fetched { have: from, whole: true }),
        other => Err(refused(other, &what)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(all: &[&str]) -> Vec<String> {
        all.iter().map(|s| s.to_string()).collect()
    }

    /// Runner's own cases for which file a name means (`tests/test_hfhub.c`, one for one), so that the fit looks
    /// at the file a later pull of the same name fetches.
    #[test]
    fn a_name_means_the_file_that_runner_would_fetch() {
        let pick = |all: &[&str], tag: Option<&str>| select(&names(all), tag);
        let one = ["README.md", "granite-4.1-3b-Q8_0.gguf", ".gitattributes"];
        assert_eq!(pick(&one, None).unwrap(), ["granite-4.1-3b-Q8_0.gguf"]);
        assert_eq!(pick(&one, Some("")).unwrap(), ["granite-4.1-3b-Q8_0.gguf"]);

        // A tag is a whole word, and case does not count. `_` ends a word, so Q4_K is in Q4_K_M and in Q4_K_S, and
        // means neither.
        let ladder = ["m-Q4_K_M.gguf", "m-Q4_K_S.gguf", "m-Q8_0.gguf", "m-Q4_K_M.gguf.envelope.json"];
        assert_eq!(pick(&ladder, Some("Q4_K_M")).unwrap(), ["m-Q4_K_M.gguf"]);
        assert_eq!(pick(&ladder, Some("q8_0")).unwrap(), ["m-Q8_0.gguf"]);
        let both = pick(&ladder, Some("Q4_K")).unwrap_err();
        assert!(both.code == "not_found" && both.message.contains("Q4_K") && both.message.contains("m-Q4_K_M.gguf"), "{both:?}");
        let none = pick(&ladder, None).unwrap_err();
        assert!(none.message.contains("m-Q8_0.gguf") && none.message.contains(":TAG"), "{none:?}");

        // A vision projector beside one model file is no second candidate.
        assert_eq!(pick(&["mmproj-model-f16.gguf", "gemma-4-E4B-it-Q4_K_M.gguf"], None).unwrap(), ["gemma-4-E4B-it-Q4_K_M.gguf"]);

        // A split file is one candidate, by its first part.
        let parts = ["big-Q8_0-00002-of-00003.gguf", "big-Q8_0-00001-of-00003.gguf", "big-Q8_0-00003-of-00003.gguf", "big-Q4_K_M.gguf"];
        assert_eq!(
            pick(&parts, Some("Q8_0")).unwrap(),
            ["big-Q8_0-00001-of-00003.gguf", "big-Q8_0-00002-of-00003.gguf", "big-Q8_0-00003-of-00003.gguf"]
        );
        assert_eq!(pick(&parts, Some("Q4_K_M")).unwrap(), ["big-Q4_K_M.gguf"]);
        assert_eq!(part_suffix("big-Q8_0-00001-of-00003.gguf"), Some((1, 3, "big-Q8_0".len())));
        assert_eq!(part_suffix("big-Q8_0-00002-of-00003.gguf").map(|p| p.0), Some(2));
        assert_eq!(part_suffix("big-Q4_K_M.gguf"), None);

        // Nothing that loads.
        assert!(pick(&["README.md", "config.json"], None).unwrap_err().message.contains("no GGUF"));

        // A file in a folder keeps its path, and is matched by its base name.
        assert_eq!(pick(&["Q4_K_M/model-Q4_K_M.gguf", "Q8_0/model-Q8_0.gguf"], Some("q4_k_m")).unwrap(), ["Q4_K_M/model-Q4_K_M.gguf"]);

        // Beyond Runner's file: a word is not part of a longer one, and the list of choices leaves projectors out.
        let gemma = ["gemma-4-E4B-it-Q4_K_M.gguf", "gemma-4-E4B-it-Q8_0.gguf", "MMPROJ-gemma.GGUF"];
        let no = pick(&gemma, Some("E4")).unwrap_err();
        assert!(
            no.message.starts_with("no GGUF file matches tag E4; the repository has: gemma-4-E4B-it-Q4_K_M.gguf, gemma-4-E4B-it-Q8_0.gguf"),
            "{no:?}"
        );
        assert!(!no.message.contains("MMPROJ"), "{no:?}");
    }

    #[test]
    fn a_split_file_is_all_of_its_parts_in_order_and_a_missing_one_is_said() {
        let whole = names(&[
            "IQ3_S/Model-IQ3_S-00002-of-00003.gguf",
            "IQ3_S/Model-IQ3_S-00001-of-00003.gguf",
            "IQ3_S/Model-IQ3_S-00003-of-00003.gguf",
            "Q8_0/Model-Q8_0.gguf",
        ]);
        assert_eq!(
            select(&whole, Some("IQ3_S")).unwrap(),
            ["IQ3_S/Model-IQ3_S-00001-of-00003.gguf", "IQ3_S/Model-IQ3_S-00002-of-00003.gguf", "IQ3_S/Model-IQ3_S-00003-of-00003.gguf"]
        );
        let lacking = names(&["M-00001-of-00003.gguf", "M-00003-of-00003.gguf"]);
        let m = select(&lacking, None).unwrap_err();
        assert_eq!((m.code, m.part), ("missing_part", Some(2)));
        assert!(m.message.contains("M-00002-of-00003.gguf"), "{m:?}");
        // A later part alone is no model, and a count of nothing is no part number.
        assert_eq!(select(&names(&["M-00002-of-00003.gguf"]), None).unwrap_err().code, "not_found");
        assert_eq!(select(&names(&["M-00001-of-00000.gguf"]), None).unwrap(), ["M-00001-of-00000.gguf"]);
    }

    #[test]
    fn a_name_that_could_lead_elsewhere_is_refused_whole() {
        for bad in ["../x.gguf", "/abs/x.gguf", "a/../x.gguf", "a//x.gguf", "a/", "C:x.gguf", "a\\x.gguf", "x\n.gguf", "./x.gguf", ""] {
            assert!(!safe_rfilename(bad), "{bad:?}");
            assert_eq!(local_name(bad), None, "{bad:?}");
            // One such name in the list, and nothing of the repository is fetched.
            let m = select(&names(&["good.gguf", bad]), None).unwrap_err();
            assert!(m.code == "not_found" && m.message.contains("is not taken"), "{bad:?}: {m:?}");
        }
        // What is kept here is kept under the last part, and only a plain name that ends in .gguf.
        assert_eq!(local_name("IQ3_S/Model-IQ3_S-00001-of-00002.gguf"), Some("Model-IQ3_S-00001-of-00002.gguf"));
        assert_eq!(local_name("Model.GGUF"), Some("Model.GGUF"));
        for odd in ["a b.gguf", "a=b.gguf", "-a.gguf", ".a.gguf", "a.bin", "folder/a$(x).gguf"] {
            assert!(safe_rfilename(odd), "{odd}");
            assert_eq!(local_name(odd), None, "{odd}");
        }
    }

    #[test]
    fn a_model_is_named_as_runner_takes_it() {
        assert_eq!(parse_spec("owner/repo").unwrap(), Spec { repo: "owner/repo".into(), tag: None });
        let s = parse_spec("Owner-1/Repo_2.x:Q4_K_M").unwrap();
        assert_eq!(
            (s.repo.as_str(), s.tag.as_deref(), s.target().as_str()),
            ("Owner-1/Repo_2.x", Some("Q4_K_M"), "Owner-1/Repo_2.x:Q4_K_M")
        );
        for bad in
            ["repo", "a/b/c", "a/..", "../b", "a/b:", "a/b:-x", "a/b:x y", "a/b?x", "a/b#x", "a /b", "https://x/a/b", "a/b:c:d", "/b", "a/"]
        {
            assert_eq!(parse_spec(bad).unwrap_err().code, Code::InvalidRequest, "{bad}");
        }
    }

    #[test]
    fn an_address_is_told_from_another_and_a_name_is_written_as_one_takes_it() {
        assert_eq!(origin("https://huggingface.co/api/models/a/b?blobs=true"), "https://huggingface.co");
        assert_eq!(origin("http://127.0.0.1:8080"), "http://127.0.0.1:8080");
        assert_ne!(origin("http://127.0.0.1:8080/x"), origin("http://127.0.0.1:8081/x"));
        assert_eq!(encoded("IQ3 S/a#b?c%.gguf"), "IQ3%20S/a%23b%3Fc%25.gguf");
        assert_eq!(content_range("bytes 0-15/100"), Some((0, 15, Some(100))));
        assert_eq!(content_range("bytes 16-31/*"), Some((16, 31, None)));
        assert_eq!(content_range("items 0-15/100"), None);
        // What a redirect led to is shown by its origin, without the signature in its query.
        let Stop::Missing(m) = unreachable("https://cdn.example/f?X-Sig=secret", "it went silent") else { panic!() };
        assert_eq!(m.message, "https://cdn.example: it went silent");
    }

    /// An origin is scheme, host and port: never a user, a path, a query or a fragment, also where no `/`
    /// follows the host. Where a client would connect is where the origin says.
    #[test]
    fn an_origin_keeps_no_user_query_or_fragment() {
        // A user with a password is put together here, so that the source holds no address with one.
        let user = format!("user{}secret", ':');
        for (url, shown) in [
            ("https://cdn.example.com?X-Sig=secret".to_string(), "https://cdn.example.com"),
            ("https://cdn.example.com#secret".into(), "https://cdn.example.com"),
            ("https://cdn.example.com:8443?secret".into(), "https://cdn.example.com:8443"),
            (format!("https://{user}@Cdn.Example.com:8443/p?q=secret#secret"), "https://cdn.example.com:8443"),
            ("https://secret@cdn.example.com".into(), "https://cdn.example.com"),
            // The host is the one a client reads: after the last `@`, before the first `/`, `?` or `#`.
            ("https://evil.example.com?@hub.example.org/x".into(), "https://evil.example.com"),
            ("https://evil.example.com#@hub.example.org/x".into(), "https://evil.example.com"),
            ("https://hub.example.org@evil.example.com/x".into(), "https://evil.example.com"),
            ("HTTPS://HuggingFace.co/x".into(), "https://huggingface.co"),
        ] {
            assert_eq!(origin(&url), shown, "{url}");
            let Stop::Missing(m) = unreachable(&url, "it went silent") else { panic!() };
            assert!(!m.message.contains("secret") && !m.message.contains('@'), "{url}: {m:?}");
        }
    }

    /// A redirect is followed to a plain address or to a path on the same origin, and to nothing else.
    #[test]
    fn a_redirect_with_a_user_or_odd_characters_is_not_followed() {
        let at = "https://huggingface.co/o/m/resolve/r/M.gguf";
        assert_eq!(followed(at, "https://cdn.example.com/f?sig=1").as_deref(), Some("https://cdn.example.com/f?sig=1"));
        assert_eq!(followed(at, "https://cdn.example.com?sig=1").as_deref(), Some("https://cdn.example.com?sig=1"));
        assert_eq!(followed(at, "/api/x").as_deref(), Some("https://huggingface.co/api/x"));
        for to in [
            format!("https://user{}pw@cdn.example.com/f", ':'),
            "https://hub.example.org@evil.example.com/f".into(),
            "https://evil.example.com\\@hub.example.org/f".into(),
            "https://cdn.example.com/a b".into(),
            "https://cdn.example.com/\u{1}".into(),
            "//evil.example.com/f".into(),
            "ftp://cdn.example.com/f".into(),
            "evil.example.com/f".into(),
            "https://".into(),
            "https:///f".into(),
            String::new(),
        ] {
            assert_eq!(followed(at, &to), None, "{to:?}");
        }
    }

    /// The library's text is never shown: it can carry the address, and so a signed query.
    #[test]
    fn a_failure_is_told_in_this_programs_words() {
        let leaky = std::io::Error::other("https://cdn.example.com/f?X-Sig=secret");
        for e in [
            ureq::Error::Io(leaky),
            ureq::Error::BadUri("https://cdn.example.com/f?X-Sig=secret".into()),
            ureq::Error::RequireHttpsOnly("http://cdn.example.com/f?X-Sig=secret".into()),
            ureq::Error::ConnectProxyFailed(format!("https://user{}secret@proxy.example.com", ':')),
            ureq::Error::HostNotFound,
        ] {
            let words = transport(&e);
            assert!(!words.contains("secret") && !words.contains("example"), "{e:?}: {words}");
        }
        assert_eq!(broken(&std::io::Error::from(std::io::ErrorKind::ConnectionRefused)), "it refused the connection");
        assert_eq!(broken(&std::io::Error::other("https://cdn.example/?secret")), "the connection failed");
    }
}
