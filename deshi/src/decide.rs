//! An owner decision on a terminal permission prompt, from the Dojo desktop.
//!
//! Dojo gives a local Deshi pane `DOJO_DECIDE_SOCKET`: a Unix socket in a private folder that Dojo listens on. While
//! the terminal asks about a plain `bash` call, Deshi opens one connection for that prompt. It sends nothing until
//! the kernel says the listener is this process's parent and runs as its user. Then it sends one offer line, with
//! the whole command. The desktop answers with one decision line, allow once or deny, and closes.
//!
//! The terminal stays live and decides when it answers first. The connection lives exactly as long as the prompt,
//! so a decision that comes after the terminal answered, after a cancel, or after Deshi went away reaches nothing.
//! The desktop can never remember or widen a grant. The wire is in `Tests/contract/deshi-decide`.

use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::OsString;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// Where Dojo listens. Set only for a local Deshi pane that Dojo started directly.
pub const SOCKET_ENV: &str = "DOJO_DECIDE_SOCKET";
/// The wire's version: `v` on every line.
pub const WIRE: u64 = 1;
/// Each line, each way, newline included.
pub const MAX_LINE_BYTES: usize = 64 * 1024;
/// The longest command offered. A longer one is asked about in the terminal only, never cut short.
pub const MAX_COMMAND_BYTES: usize = 4096;
const MAX_COMMAND_LINES: usize = 4;
/// The desktop has this long to take the whole offer. Then the connection is closed and the terminal asks alone.
pub const OFFER_DEADLINE: Duration = Duration::from_secs(2);

/// What the desktop may decide. Nothing that is remembered or covers more than this one call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeskDecision {
    AllowOnce,
    Deny,
}

/// Who answered a permission prompt, as `PermissionResolved` names it in `by`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AnsweredBy {
    Terminal,
    Desktop,
}

impl AnsweredBy {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Terminal => "terminal",
            Self::Desktop => "desktop",
        }
    }
}

/// The desktop that may be asked: its socket, and who has to be listening on it. Fixed at startup.
#[derive(Debug, Clone)]
pub struct Desk {
    socket: PathBuf,
    #[cfg(unix)]
    parent: libc::pid_t,
    #[cfg(unix)]
    euid: libc::uid_t,
}

/// One offer: the line to send, and the approval it is about.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offer {
    line: Vec<u8>,
    approval_id: String,
}

impl Offer {
    /// The line as sent, newline included.
    pub fn line(&self) -> &[u8] {
        &self.line
    }
}

/// The offer for a prompt, or None when this prompt is the terminal's alone.
///
/// Only a plain `bash` call is offered: a command and nothing else that changes how it runs (`background` or
/// `fresh` may be there only as `false`, their default). Not when Runner synthesized the arguments, not when the
/// command is empty, longer than [`MAX_COMMAND_BYTES`], or has a character that would show something other than
/// what runs: a control character other than tab and newline (escape sequences and NUL among them), or an
/// invisible or direction-changing one.
pub fn offer(tool: &str, args: &Value, synthesized: bool, approval_id: &str, run_id: Option<&str>) -> Option<Offer> {
    if tool != "bash" || synthesized {
        return None;
    }
    let approval_id = crate::dojo::canonical_assignment(approval_id)?;
    let run_id = crate::dojo::canonical_assignment(run_id?)?;
    let mut command = None;
    for (key, value) in args.as_object()? {
        match key.as_str() {
            "command" => command = Some(value.as_str()?),
            "background" | "fresh" if value == &Value::Bool(false) => {}
            _ => return None,
        }
    }
    let command = command?;
    if command.len() > MAX_COMMAND_BYTES
        || command.split('\n').enumerate().any(|(i, line)| i >= MAX_COMMAND_LINES || line.trim().is_empty())
        || !command.chars().all(shows_as_it_runs)
    {
        return None;
    }
    let body = json!({
        "v": WIRE,
        "type": "offer",
        "approval_id": approval_id,
        "run_id": run_id,
        "tool": "bash",
        "choices": ["allow_once", "deny"],
        "preview": { "kind": "command", "text": command },
    });
    let mut line = serde_json::to_vec(&body).ok()?;
    line.push(b'\n');
    (line.len() <= MAX_LINE_BYTES).then_some(Offer { line, approval_id })
}

/// The command runs where the desktop says it does: the persistent shell, when there is one, is still in the
/// workspace Deshi started in. The desktop names only that workspace, so after a `cd` elsewhere the terminal asks
/// alone. The shell reports its directory resolved (`pwd -P`), so the workspace is compared both as given and resolved.
pub fn shell_in_workspace(shell: Option<&std::path::Path>, workspace: &std::path::Path) -> bool {
    match shell {
        None => true,
        Some(dir) => dir == workspace || std::fs::canonicalize(workspace).is_ok_and(|w| w == dir),
    }
}

/// A character a preview may hold: one that shows on screen as what runs.
pub(crate) fn shows_as_it_runs(c: char) -> bool {
    if c == '\n' || c == '\t' {
        return true;
    }
    if c.is_ascii() {
        return !c.is_control();
    }
    static HIDDEN: std::sync::LazyLock<regex::Regex> = std::sync::LazyLock::new(|| {
        regex::Regex::new(r"[\p{Cf}\p{Cc}\p{Zl}\p{Zp}\u034F\u115F\u1160\u3164\uFFA0\u2065]").unwrap()
    });
    !HIDDEN.is_match(c.encode_utf8(&mut [0; 4]))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DecisionLine {
    v: u64,
    #[serde(rename = "type")]
    kind: String,
    approval_id: String,
    decision: String,
}

/// The desktop's whole answer, as read up to its end: one decision line about this approval, or nothing.
pub fn parse_decision(bytes: &[u8], approval_id: &str) -> Option<DeskDecision> {
    let body = bytes.strip_suffix(b"\n")?;
    if body.contains(&b'\n') || body.contains(&b'\r') || bytes.len() > MAX_LINE_BYTES {
        return None;
    }
    let line: DecisionLine = serde_json::from_slice(body).ok()?;
    if line.v != WIRE || line.kind != "decision" || line.approval_id != approval_id {
        return None;
    }
    match line.decision.as_str() {
        "allow_once" => Some(DeskDecision::AllowOnce),
        "deny" => Some(DeskDecision::Deny),
        _ => None,
    }
}

impl Desk {
    /// The desktop to ask, from `DOJO_DECIDE_SOCKET` at startup. None for a Deshi a tool started, outside an
    /// interactive terminal session, for a path that is not absolute or does not fit a socket address, and when
    /// this process has no parent of its own left (its parent id is 1 or less).
    pub fn from_env(socket: Option<OsString>, tool_child: bool, interactive: bool) -> Option<Desk> {
        if tool_child || !interactive {
            return None;
        }
        let socket = PathBuf::from(socket?);
        #[cfg(unix)]
        {
            if !socket.is_absolute() || sys::address(&socket).is_none() {
                return None;
            }
            // SAFETY: getppid and geteuid cannot fail.
            let (parent, euid) = unsafe { (libc::getppid(), libc::geteuid()) };
            (parent > 1).then_some(Desk { socket, parent, euid })
        }
        #[cfg(not(unix))]
        {
            let _ = socket;
            None
        }
    }

    /// A desk that expects `parent` and `euid` on the other end, for a test that plays the listener itself.
    #[cfg(all(test, unix))]
    pub(crate) fn expecting(socket: PathBuf, parent: libc::pid_t, euid: libc::uid_t) -> Desk {
        Desk { socket, parent, euid }
    }

    /// Opens the connection for one prompt, once the terminal shows it and reads keys. None unless the socket and
    /// its folder are this user's and private, and the listener is this process's parent, running as this user.
    /// Nothing is sent before those checks pass.
    #[cfg(unix)]
    pub fn open(&self, offer: Offer) -> Option<Pending> {
        // SAFETY: getppid cannot fail.
        if unsafe { libc::getppid() } != self.parent {
            return None;
        }
        self.connect_checked(offer)
    }

    /// The checks after the parent's: the socket's and its folder's owner and mode, then the kernel's peer record.
    #[cfg(unix)]
    fn connect_checked(&self, offer: Offer) -> Option<Pending> {
        if !sys::private_socket(&self.socket, self.euid) {
            return None;
        }
        let fd = sys::connect(&self.socket)?;
        let (pid, uid) = sys::peer(&fd)?;
        if pid != self.parent || uid != self.euid {
            return None;
        }
        Some(Pending::new(fd, offer, Instant::now() + OFFER_DEADLINE))
    }
}

/// One prompt's connection: the offer going out, the answer coming in. Dropping it closes the connection.
#[cfg(unix)]
pub struct Pending {
    fd: Option<std::os::fd::OwnedFd>,
    offer: Offer,
    sent: usize,
    deadline: Instant,
    answer: Vec<u8>,
}

#[cfg(unix)]
impl Pending {
    pub(crate) fn new(fd: std::os::fd::OwnedFd, offer: Offer, deadline: Instant) -> Pending {
        Pending { fd: Some(fd), offer, sent: 0, deadline, answer: Vec::new() }
    }

    pub fn is_open(&self) -> bool {
        self.fd.is_some()
    }

    fn offered(&self) -> bool {
        self.sent == self.offer.line.len()
    }

    /// What to wait for: the rest of the offer to go out, and the answer.
    pub fn poll_fd(&self) -> Option<libc::pollfd> {
        use std::os::fd::AsRawFd;
        let fd = self.fd.as_ref()?;
        let events = libc::POLLIN | if self.offered() { 0 } else { libc::POLLOUT };
        Some(libc::pollfd { fd: fd.as_raw_fd(), events, revents: 0 })
    }

    /// How long until the offer's time runs out, while some of it is still to go.
    pub fn timeout(&self, now: Instant) -> Option<Duration> {
        (self.is_open() && !self.offered()).then(|| self.deadline.saturating_duration_since(now))
    }

    /// Closes the connection when the desktop has not taken the whole offer in time.
    pub fn expire(&mut self, now: Instant) {
        if !self.offered() && now >= self.deadline {
            self.close();
        }
    }

    fn close(&mut self) {
        self.fd = None;
    }

    /// Moves the connection on after `poll` reported `revents`. A decision comes back once the desktop sent its
    /// line and closed. Anything else that does not follow the wire closes the connection without a decision, and
    /// the terminal goes on asking alone.
    pub fn ready(&mut self, revents: libc::c_short, now: Instant) -> Option<DeskDecision> {
        self.expire(now);
        let fd = self.fd.as_ref()?;
        if revents & (libc::POLLERR | libc::POLLNVAL) != 0 {
            self.close();
            return None;
        }
        if revents & libc::POLLOUT != 0 && !self.offered() {
            match sys::send(fd, &self.offer.line[self.sent..]) {
                Ok(n) => self.sent += n,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(_) => {
                    self.close();
                    return None;
                }
            }
        }
        if revents & (libc::POLLIN | libc::POLLHUP) == 0 {
            return None;
        }
        let mut buf = [0u8; 4096];
        loop {
            let Some(fd) = self.fd.as_ref() else { return None };
            match sys::recv(fd, &mut buf) {
                Ok(0) => {
                    // The desktop closed. A decision counts only after the whole offer went out.
                    let decision = if self.offered() { parse_decision(&self.answer, &self.offer.approval_id) } else { None };
                    self.close();
                    return decision;
                }
                Ok(n) => {
                    self.answer.extend_from_slice(&buf[..n]);
                    if self.answer.len() > MAX_LINE_BYTES {
                        self.close();
                        return None;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => return None,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => {
                    self.close();
                    return None;
                }
            }
        }
    }
}

#[cfg(unix)]
mod sys {
    use std::io;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    use std::path::Path;

    /// The socket address for `path`, when it fits with its terminating NUL.
    pub fn address(path: &Path) -> Option<(libc::sockaddr_un, libc::socklen_t)> {
        let bytes = path.as_os_str().as_bytes();
        // SAFETY: an all-zero sockaddr_un is valid.
        let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
        if bytes.is_empty() || bytes.contains(&0) || bytes.len() >= addr.sun_path.len() {
            return None;
        }
        addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
        for (to, from) in addr.sun_path.iter_mut().zip(bytes) {
            *to = *from as libc::c_char;
        }
        let len = std::mem::offset_of!(libc::sockaddr_un, sun_path) + bytes.len() + 1;
        #[cfg(target_vendor = "apple")]
        {
            addr.sun_len = len as u8;
        }
        Some((addr, len as libc::socklen_t))
    }

    /// The socket is a socket of this user's, in a folder that is this user's and closed to everyone else.
    pub fn private_socket(path: &Path, euid: libc::uid_t) -> bool {
        let Some(folder) = path.parent() else { return false };
        let (Ok(socket), Ok(dir)) = (std::fs::symlink_metadata(path), std::fs::symlink_metadata(folder)) else {
            return false;
        };
        socket.file_type().is_socket()
            && socket.uid() == euid
            && dir.is_dir()
            && dir.uid() == euid
            && dir.mode() & 0o077 == 0
    }

    /// A connection that is made at once or not at all: a listener with a full queue never holds the prompt up.
    pub fn connect(path: &Path) -> Option<OwnedFd> {
        let (addr, len) = address(path)?;
        #[cfg(any(target_os = "linux", target_os = "android"))]
        // SAFETY: plain socket call; the result is checked.
        let raw = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK, 0) };
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        // SAFETY: plain socket call; the result is checked.
        let raw = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
        if raw < 0 {
            return None;
        }
        // SAFETY: raw is a socket this function just opened and owns.
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        // SAFETY: fcntl and setsockopt on our own descriptor, with valid arguments.
        unsafe {
            let flags = libc::fcntl(raw, libc::F_GETFL);
            if libc::fcntl(raw, libc::F_SETFD, libc::FD_CLOEXEC) != 0
                || flags < 0
                || libc::fcntl(raw, libc::F_SETFL, flags | libc::O_NONBLOCK) != 0
            {
                return None;
            }
            #[cfg(target_vendor = "apple")]
            {
                let on: libc::c_int = 1;
                let size = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
                if libc::setsockopt(raw, libc::SOL_SOCKET, libc::SO_NOSIGPIPE, &on as *const _ as *const libc::c_void, size) != 0 {
                    return None;
                }
            }
        }
        // SAFETY: addr is a valid sockaddr_un of length len.
        let rc = unsafe { libc::connect(fd.as_raw_fd(), &addr as *const _ as *const libc::sockaddr, len) };
        (rc == 0).then_some(fd)
    }

    /// The listener's process and user, as the kernel recorded them for this connection.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    pub fn peer(fd: &OwnedFd) -> Option<(libc::pid_t, libc::uid_t)> {
        // SAFETY: an all-zero ucred is valid; getsockopt writes at most len bytes into it.
        let mut cred: libc::ucred = unsafe { std::mem::zeroed() };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(fd.as_raw_fd(), libc::SOL_SOCKET, libc::SO_PEERCRED, &mut cred as *mut _ as *mut libc::c_void, &mut len)
        };
        (rc == 0 && len as usize == std::mem::size_of::<libc::ucred>()).then_some((cred.pid, cred.uid))
    }

    /// The listener's process and user, as the kernel recorded them for this connection.
    #[cfg(target_vendor = "apple")]
    pub fn peer(fd: &OwnedFd) -> Option<(libc::pid_t, libc::uid_t)> {
        let mut pid: libc::pid_t = 0;
        let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
        let (mut uid, mut gid): (libc::uid_t, libc::gid_t) = (0, 0);
        // SAFETY: getsockopt writes at most len bytes into pid; getpeereid writes two plain integers.
        let ok = unsafe {
            libc::getsockopt(fd.as_raw_fd(), libc::SOL_LOCAL, libc::LOCAL_PEERPID, &mut pid as *mut _ as *mut libc::c_void, &mut len) == 0
                && len as usize == std::mem::size_of::<libc::pid_t>()
                && libc::getpeereid(fd.as_raw_fd(), &mut uid, &mut gid) == 0
        };
        ok.then_some((pid, uid))
    }

    /// Elsewhere the listener cannot be named, so the desktop is never asked.
    #[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
    pub fn peer(_fd: &OwnedFd) -> Option<(libc::pid_t, libc::uid_t)> {
        None
    }

    pub fn send(fd: &OwnedFd, bytes: &[u8]) -> io::Result<usize> {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let flags = libc::MSG_NOSIGNAL;
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        let flags = 0;
        // SAFETY: bytes is a valid buffer of its length.
        let n = unsafe { libc::send(fd.as_raw_fd(), bytes.as_ptr() as *const libc::c_void, bytes.len(), flags) };
        if n < 0 { Err(io::Error::last_os_error()) } else { Ok(n as usize) }
    }

    pub fn recv(fd: &OwnedFd, buf: &mut [u8]) -> io::Result<usize> {
        // SAFETY: buf is a valid, writable buffer of its length.
        let n = unsafe { libc::recv(fd.as_raw_fd(), buf.as_mut_ptr() as *mut libc::c_void, buf.len(), 0) };
        if n < 0 { Err(io::Error::last_os_error()) } else { Ok(n as usize) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    const APPROVAL: &str = "00000000-0000-4000-8000-000000000002";
    const RUN: &str = "00000000-0000-4000-8000-000000000001";

    fn fixtures() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../Tests/contract/deshi-decide")
    }

    fn fixture(name: &str) -> Value {
        let path = fixtures().join(name);
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))).unwrap()
    }

    fn bash(args: Value) -> Option<Offer> {
        offer("bash", &args, false, APPROVAL, Some(RUN))
    }

    fn line_value(o: &Offer) -> Value {
        serde_json::from_slice(o.line()).unwrap()
    }

    /// With DESHI_UPDATE_DECIDE_FIXTURES=1 the offer fixture is written from what is built, to be read before it is
    /// committed. Otherwise the offer has to be the fixture, field for field.
    #[test]
    fn the_offer_is_the_fixture_on_one_line() {
        let o = bash(json!({"command": "cargo test --workspace\nprintf 'done\\n'"})).unwrap();
        let text = std::str::from_utf8(o.line()).unwrap();
        assert!(text.ends_with('\n') && text.matches('\n').count() == 1, "one compact line: {text}");
        if std::env::var_os("DESHI_UPDATE_DECIDE_FIXTURES").is_some() {
            std::fs::write(fixtures().join("offer-bash.json"), serde_json::to_string_pretty(&line_value(&o)).unwrap() + "\n")
                .unwrap();
        }
        assert_eq!(line_value(&o), fixture("offer-bash.json"));
    }

    #[test]
    fn only_a_plain_bash_call_with_a_whole_safe_preview_is_offered() {
        let ok = |args: Value| bash(args).is_some();
        assert!(ok(json!({"command": "ls"})));
        assert!(ok(json!({"command": "ls", "background": false, "fresh": false})));
        assert!(ok(json!({"command": "printf 'a\tb'\nls"})));
        assert!(ok(json!({"command": "x".repeat(MAX_COMMAND_BYTES)})));
        assert!(ok(json!({"command": "echo café ✓"})));
        assert!(ok(json!({"command": "one\ntwo\nthree\nfour"})));
        for command in ["one\n\nlast", "one\n \t \nlast", "one\ntwo\nthree\nfour\nfive", "one\n"] {
            assert!(!ok(json!({"command": command})), "{command:?}");
        }
        for hidden in ['\u{ad}', '\u{600}', '\u{605}', '\u{e0001}', '\u{e0020}', '\u{e007f}', '\u{1d173}', '\u{1d17a}',
                       '\u{3164}', '\u{115f}', '\u{1160}', '\u{ffa0}', '\u{34f}'] {
            assert!(!ok(json!({"command": format!("echo a{hidden}b")})), "{hidden:?}");
        }
        for args in [
            json!({"command": "ls", "timeout_secs": 60}),
            json!({"command": "ls", "background": true}),
            json!({"command": "ls", "fresh": true}),
            json!({"command": "ls", "fresh": "false"}),
            json!({"command": "ls", "description": "list"}),
            json!({"command": ""}),
            json!({"command": "  \n"}),
            json!({"command": 7}),
            json!({}),
            json!(["ls"]),
            json!({"command": "x".repeat(MAX_COMMAND_BYTES + 1)}),
            json!({"command": "echo \u{1b}[31mred"}),
            json!({"command": "echo a\u{0}b"}),
            json!({"command": "echo a\rrm -rf b"}),
            json!({"command": "echo \u{7f}"}),
            json!({"command": "echo \u{85}"}),
            json!({"command": "echo \u{202e}txt.sh"}),
            json!({"command": "echo \u{2066}a\u{2069}"}),
            json!({"command": "echo a\u{200b}b"}),
            json!({"command": "echo \u{feff}"}),
            json!({"command": "echo a\u{2028}b"}),
        ] {
            assert!(!ok(args.clone()), "{args}");
        }
        let args = json!({"command": "ls"});
        assert!(offer("bash", &args, true, APPROVAL, Some(RUN)).is_none(), "synthesized");
        for tool in ["edit", "write", "read", "mcp__x__bash", "Bash"] {
            assert!(offer(tool, &args, false, APPROVAL, Some(RUN)).is_none(), "{tool}");
        }
        assert!(offer("bash", &args, false, APPROVAL, None).is_none(), "no run");
        assert!(offer("bash", &args, false, "not-an-id", Some(RUN)).is_none());
        assert!(offer("bash", &args, false, APPROVAL, Some("A0000000-0000-4000-8000-000000000001")).is_none());
    }

    #[test]
    fn only_allow_once_or_deny_for_this_approval_on_one_line_counts() {
        for (name, want) in [("decision-allow-once.json", DeskDecision::AllowOnce), ("decision-deny.json", DeskDecision::Deny)] {
            let mut line = serde_json::to_vec(&fixture(name)).unwrap();
            line.push(b'\n');
            assert_eq!(parse_decision(&line, APPROVAL), Some(want), "{name}");
        }
        let good = r#"{"v":1,"type":"decision","approval_id":"00000000-0000-4000-8000-000000000002","decision":"allow_once"}"#;
        assert_eq!(parse_decision(format!("{good}\n").as_bytes(), APPROVAL), Some(DeskDecision::AllowOnce));
        for bad in [
            good.to_string(),
            format!("{good}\n\n"),
            format!("{good}\n{good}\n"),
            format!("{good}\r\n"),
            good.replace("allow_once", "allow_session") + "\n",
            good.replace("allow_once", "allow_scope") + "\n",
            good.replace("allow_once", "ALLOW_ONCE") + "\n",
            good.replace("\"v\":1", "\"v\":2") + "\n",
            good.replace("\"v\":1", "\"v\":\"1\"") + "\n",
            good.replace("decision\",", "offer\",") + "\n",
            good.replace("000000000002", "000000000003") + "\n",
            good.replace("}", ",\"scope\":\"*\"}") + "\n",
            good.replace("}", ",\"decision\":\"deny\"}") + "\n",
            good.replace(",\"decision\":\"allow_once\"", "") + "\n",
            "garbage\n".into(),
            "\n".into(),
            String::new(),
            format!("{}\n", " ".repeat(MAX_LINE_BYTES)),
        ] {
            assert_eq!(parse_decision(bad.as_bytes(), APPROVAL), None, "{bad:?}");
        }
    }

    #[test]
    fn only_a_shell_still_in_the_starting_workspace_is_offered() {
        let dir = tempfile::tempdir().unwrap();
        let work = dir.path().join("work");
        std::fs::create_dir_all(work.join("sub")).unwrap();
        let resolved = std::fs::canonicalize(&work).unwrap();
        assert!(shell_in_workspace(None, &work), "no shell yet: it starts in the workspace");
        assert!(shell_in_workspace(Some(&work), &work));
        assert!(shell_in_workspace(Some(&resolved), &work), "pwd -P of the same folder");
        assert!(!shell_in_workspace(Some(&resolved.join("sub")), &work), "after cd sub");
        assert!(!shell_in_workspace(Some(dir.path()), &work), "after cd ..");
        #[cfg(unix)]
        {
            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&work, &link).unwrap();
            assert!(shell_in_workspace(Some(&resolved), &link), "a workspace reached through a link");
        }
    }

    #[test]
    fn answered_by_names_the_hook_values() {
        assert_eq!((AnsweredBy::Terminal.as_str(), AnsweredBy::Desktop.as_str()), ("terminal", "desktop"));
    }

    #[cfg(unix)]
    mod wire {
        use super::*;
        use std::io::{Read, Write};
        use std::os::fd::OwnedFd;
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::net::{UnixListener, UnixStream};

        fn ids() -> (libc::pid_t, libc::uid_t) {
            // SAFETY: getpid and geteuid cannot fail.
            unsafe { (libc::getpid(), libc::geteuid()) }
        }

        /// A private folder with a listener in it, played by this test process.
        fn listener() -> (tempfile::TempDir, PathBuf, UnixListener) {
            let dir = tempfile::tempdir().unwrap();
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
            let path = dir.path().join("d.sock");
            let listener = UnixListener::bind(&path).unwrap();
            (dir, path, listener)
        }

        fn an_offer() -> Offer {
            bash(json!({"command": "ls -la"})).unwrap()
        }

        /// Runs `pending` until it decides or closes, as the key loop would, without a terminal.
        fn drive(pending: &mut Pending, within: Duration) -> Option<DeskDecision> {
            let end = Instant::now() + within;
            while pending.is_open() && Instant::now() < end {
                let Some(mut pfd) = pending.poll_fd() else { break };
                // SAFETY: one valid pollfd.
                unsafe { libc::poll(&mut pfd, 1, 20) };
                if let Some(d) = pending.ready(pfd.revents, Instant::now()) {
                    return Some(d);
                }
                pending.expire(Instant::now());
            }
            None
        }

        /// The test process plays Deshi's parent: the desk expects this process's own id on the listener.
        fn desk(path: &Path) -> Desk {
            let (pid, euid) = ids();
            Desk::expecting(path.to_path_buf(), pid, euid)
        }

        #[test]
        fn the_listener_gets_the_offer_and_its_decision_decides_once() {
            let (_dir, path, listener) = listener();
            for (answer, want) in [("allow_once", DeskDecision::AllowOnce), ("deny", DeskDecision::Deny)] {
                // The parent comparison is Desk::open's own; here the parent is played by this process.
                let mut pending = desk(&path).connect_checked(an_offer()).expect("connects");
                let (mut desktop, _) = listener.accept().unwrap();
                assert_eq!(drive(&mut pending, Duration::from_millis(200)), None);
                let mut got = vec![0u8; an_offer().line().len()];
                desktop.read_exact(&mut got).unwrap();
                assert_eq!(got, an_offer().line());
                write!(desktop, "{{\"v\":1,\"type\":\"decision\",\"approval_id\":\"{APPROVAL}\",\"decision\":\"{answer}\"}}\n").unwrap();
                drop(desktop);
                assert_eq!(drive(&mut pending, Duration::from_secs(2)), Some(want));
                assert!(!pending.is_open(), "closed after the decision");
            }
        }

        #[test]
        fn a_listener_that_is_not_the_parent_gets_nothing() {
            let (_dir, path, listener) = listener();
            let (pid, euid) = ids();
            let desk = Desk::expecting(path.clone(), pid + 1, euid);
            assert!(desk.connect_checked(an_offer()).is_none());
            let (mut desktop, _) = listener.accept().unwrap();
            let mut got = Vec::new();
            desktop.read_to_end(&mut got).unwrap();
            assert!(got.is_empty(), "no byte before the check");
        }

        #[test]
        fn a_socket_of_another_user_is_not_even_connected_to() {
            let (_dir, path, listener) = listener();
            let (pid, euid) = ids();
            assert!(Desk::expecting(path, pid, euid + 1).connect_checked(an_offer()).is_none());
            listener.set_nonblocking(true).unwrap();
            assert!(listener.accept().is_err_and(|e| e.kind() == std::io::ErrorKind::WouldBlock));
        }

        #[test]
        fn the_real_parent_check_refuses_a_listener_that_is_this_process() {
            // Desk::open compares with getppid: a listener in this very process is not this process's parent.
            let (_dir, path, listener) = listener();
            // SAFETY: getppid and geteuid cannot fail.
            let desk = Desk::expecting(path.clone(), unsafe { libc::getppid() }, unsafe { libc::geteuid() });
            assert!(desk.open(an_offer()).is_none());
            let (mut desktop, _) = listener.accept().unwrap();
            let mut got = Vec::new();
            desktop.read_to_end(&mut got).unwrap();
            assert!(got.is_empty());
        }

        #[test]
        fn no_connection_to_an_unsafe_or_missing_socket() {
            let (dir, path, _listener) = listener();
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
            assert!(desk(&path).connect_checked(an_offer()).is_none(), "folder open to others");
            std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
            let link = dir.path().join("link.sock");
            std::os::unix::fs::symlink(&path, &link).unwrap();
            assert!(desk(&link).connect_checked(an_offer()).is_none(), "a link");
            let plain = dir.path().join("plain");
            std::fs::write(&plain, b"").unwrap();
            assert!(desk(&plain).connect_checked(an_offer()).is_none(), "not a socket");
            assert!(desk(&dir.path().join("gone.sock")).connect_checked(an_offer()).is_none(), "missing");
        }

        #[test]
        fn a_close_without_a_line_or_a_bad_line_decides_nothing() {
            let (_dir, path, listener) = listener();
            for answer in [
                String::new(),
                format!("{{\"v\":1,\"type\":\"decision\",\"approval_id\":\"{APPROVAL}\",\"decision\":\"allow_session\"}}\n"),
                format!("{{\"v\":1,\"type\":\"decision\",\"approval_id\":\"{RUN}\",\"decision\":\"allow_once\"}}\n"),
                "x".repeat(MAX_LINE_BYTES + 1),
            ] {
                let mut pending = desk(&path).connect_checked(an_offer()).unwrap();
                let (mut desktop, _) = listener.accept().unwrap();
                drive(&mut pending, Duration::from_millis(100));
                let mut got = vec![0u8; an_offer().line().len()];
                desktop.read_exact(&mut got).unwrap();
                // The reply can exceed the socket buffer. Drain it while the desktop writes.
                let bytes = answer.len();
                let writer = std::thread::spawn(move || desktop.write_all(answer.as_bytes()));
                assert_eq!(drive(&mut pending, Duration::from_secs(2)), None, "{bytes} byte reply");
                assert!(!pending.is_open());
                writer.join().unwrap().unwrap();
                assert_eq!(pending.answer.len(), bytes);
            }
        }

        #[test]
        fn a_decision_without_its_end_is_not_yet_a_decision() {
            let (_dir, path, listener) = listener();
            let mut pending = desk(&path).connect_checked(an_offer()).unwrap();
            let (mut desktop, _) = listener.accept().unwrap();
            drive(&mut pending, Duration::from_millis(100));
            // The desktop reads the whole offer first. Closing with it unread would end the connection with a
            // reset instead of an end, and the decision would not count.
            let mut got = vec![0u8; an_offer().line().len()];
            desktop.read_exact(&mut got).unwrap();
            write!(desktop, "{{\"v\":1,\"type\":\"decision\",\"approval_id\":\"{APPROVAL}\",\"decision\":\"deny\"}}\n").unwrap();
            assert_eq!(drive(&mut pending, Duration::from_millis(200)), None);
            assert!(pending.is_open(), "waits for the desktop to close");
            drop(desktop);
            assert_eq!(drive(&mut pending, Duration::from_secs(2)), Some(DeskDecision::Deny));
        }

        #[test]
        fn an_offer_not_taken_in_time_expires_and_closes() {
            // A connection whose other end reads nothing, its buffer already full.
            let (ours, theirs) = UnixStream::pair().unwrap();
            ours.set_nonblocking(true).unwrap();
            let mut filler = &ours;
            while filler.write(&[0u8; 4096]).is_ok() {}
            let start = Instant::now();
            let mut pending = Pending::new(OwnedFd::from(ours), an_offer(), start + Duration::from_millis(150));
            assert!(pending.timeout(start).is_some_and(|t| t <= Duration::from_millis(150)));
            assert_eq!(drive(&mut pending, Duration::from_secs(2)), None);
            assert!(!pending.is_open(), "closed when the offer's time ran out");
            assert!(start.elapsed() < Duration::from_secs(1));
            drop(theirs);
        }

        #[test]
        fn a_reply_after_the_prompt_ended_reaches_nothing() {
            let (_dir, path, listener) = listener();
            let mut pending = desk(&path).connect_checked(an_offer()).unwrap();
            let (mut desktop, _) = listener.accept().unwrap();
            drive(&mut pending, Duration::from_millis(100));
            // The terminal answered: the prompt drops its connection.
            drop(pending);
            let mut got = Vec::new();
            desktop.read_to_end(&mut got).unwrap();
            assert_eq!(got, an_offer().line(), "the offer, then the end");
            let late = format!("{{\"v\":1,\"type\":\"decision\",\"approval_id\":\"{APPROVAL}\",\"decision\":\"allow_once\"}}\n");
            // The write may land in a buffer nobody reads, or fail; either way nothing decides.
            let _ = desktop.write_all(late.as_bytes());
        }

        #[test]
        fn from_env_is_off_for_tool_children_headless_runs_and_bad_paths() {
            let good = Some(OsString::from("/run/user/1000/dojo-decide-x/d.sock"));
            assert!(Desk::from_env(good.clone(), true, true).is_none(), "tool child");
            assert!(Desk::from_env(good.clone(), false, false).is_none(), "not interactive");
            assert!(Desk::from_env(None, false, true).is_none());
            assert!(Desk::from_env(Some("relative/d.sock".into()), false, true).is_none());
            assert!(Desk::from_env(Some(format!("/{}", "x".repeat(200)).into()), false, true).is_none(), "too long");
            assert!(Desk::from_env(Some("".into()), false, true).is_none());
            // SAFETY: getppid cannot fail.
            let has_parent = unsafe { libc::getppid() } > 1;
            assert_eq!(Desk::from_env(good, false, true).is_some(), has_parent);
        }
    }
}
