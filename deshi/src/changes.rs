//! `deshi changes`: the file changes one session recorded, for Dojo's change view.
//!
//! Read only, and only from the session's own file: the checkpoints that `edit` and `write` left there. No setting,
//! hook, MCP server, project file, model or network is read or asked, and no file of the workspace is opened, not
//! even to look at it. Nothing is written. The session is the one named, in the workspace given: there is no
//! fallback to another or to the latest one, and a session of another workspace is refused.
use crate::checkpoints::FileCheckpoint;
use crate::session::SessionEntry;
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, BufReader};
use std::path::Path;

pub const SCHEMA: &str = "deshi.changes.v1";
/// Most of one diff, as JSON text with its escaping.
pub const MAX_DIFF_BYTES: usize = 16 * 1024;
/// Most of the whole answer as it is printed: the JSON text with its escaping and the newline after it.
pub const MAX_OUTPUT_BYTES: usize = 256 * 1024;
/// What the JSON itself may take of it.
const JSON_BUDGET: usize = MAX_OUTPUT_BYTES - 1;
/// Largest side of a change, in bytes and in lines, that a diff is made of. A larger one is not diffed at all.
pub const MAX_DIFF_INPUT_BYTES: usize = 128 * 1024;
pub const MAX_DIFF_INPUT_LINES: usize = 4000;
/// Longest line of the session file that is read. Deshi's own are far shorter: a checkpoint holds at most two
/// snapshots of 4 MiB. A longer line is passed over.
const MAX_LINE_BYTES: u64 = 32 * 1024 * 1024;

/// What is asked for.
#[derive(Debug, Clone, Copy)]
pub struct Ask<'a> {
    /// The workspace, as Deshi names it when it starts there.
    pub cwd: &'a Path,
    pub session_dir: Option<&'a Path>,
    pub session_id: Option<&'a str>,
    /// Each change's unified diff as well.
    pub diff: bool,
}

/// Why there is no answer: a code a program can act on, and a sentence.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
}

fn failure(code: &'static str, message: impl Into<String>) -> Failure {
    Failure { code, message: message.into() }
}

/// A session id as Dojo hands one out and checks it: an ASCII letter or digit first, then letters, digits, `-` or
/// `_`, 128 at most. Dojo's ids are lowercase UUIDs, Deshi's own twelve hex digits.
pub fn valid_session_id(id: &str) -> bool {
    let b = id.as_bytes();
    (1..=128).contains(&b.len())
        && b[0].is_ascii_alphanumeric()
        && b.iter().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
}

/// The model's id for a tool call, when it is a short plain token.
fn safe_call_id(id: &str) -> Option<&str> {
    let plain = id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'));
    ((1..=64).contains(&id.len()) && plain).then_some(id)
}

/// What the session file holds that a change view needs.
struct Recorded {
    cwd: Option<String>,
    checkpoints: Vec<FileCheckpoint>,
    undone: HashSet<String>,
    /// The tool call each tool-result message answered, by its node.
    calls: HashMap<String, String>,
}

/// One line of `reader` into `raw`, with its newline. Ok(false) at the end, and for a last line without its newline,
/// which may still be being written. A line longer than [`MAX_LINE_BYTES`] is read past and left empty.
fn next_line(reader: &mut impl BufRead, raw: &mut Vec<u8>) -> std::io::Result<bool> {
    next_line_within(reader, raw, MAX_LINE_BYTES)
}

fn next_line_within(reader: &mut impl BufRead, raw: &mut Vec<u8>, most: u64) -> std::io::Result<bool> {
    raw.clear();
    std::io::Read::take(&mut *reader, most).read_until(b'\n', raw)?;
    if raw.last() == Some(&b'\n') {
        return Ok(true);
    }
    if (raw.len() as u64) < most {
        return Ok(false);
    }
    // Too long: the rest of it is skipped, a piece at a time.
    raw.clear();
    loop {
        let piece = reader.fill_buf()?;
        if piece.is_empty() {
            return Ok(false);
        }
        if let Some(at) = piece.iter().position(|b| *b == b'\n') {
            reader.consume(at + 1);
            return Ok(true);
        }
        let n = piece.len();
        reader.consume(n);
    }
}

/// Reads the session file line by line. Only whole lines count: one without its newline at the end may still be
/// being written, and a line that is no entry is passed over, as Deshi passes over it when it opens the session.
fn read(path: &Path) -> Result<Recorded, Failure> {
    let unreadable = |e: std::io::Error| failure("unreadable", format!("{}: {e}", path.display()));
    let file = crate::session::open_regular_no_follow(path).map_err(unreadable)?;
    let mut reader = BufReader::new(file);
    let mut found = Recorded { cwd: None, checkpoints: vec![], undone: HashSet::new(), calls: HashMap::new() };
    let mut raw = Vec::new();
    loop {
        if !next_line(&mut reader, &mut raw).map_err(unreadable)? {
            break;
        }
        let Ok(line) = std::str::from_utf8(&raw) else { continue };
        let Ok(entry) = serde_json::from_str::<SessionEntry>(line) else { continue };
        match entry {
            SessionEntry::Header { cwd, .. } if found.cwd.is_none() => found.cwd = Some(cwd),
            SessionEntry::Message { id: Some(id), message, .. } if message.role == "tool" => {
                if let Some(call) = message.tool_call_id {
                    found.calls.insert(id, call);
                }
            }
            SessionEntry::Checkpoint { checkpoint } => found.checkpoints.push(checkpoint),
            SessionEntry::CheckpointUndo { checkpoint_ids, .. } => found.undone.extend(checkpoint_ids),
            SessionEntry::CheckpointRestore { checkpoint_ids, .. } => {
                for id in checkpoint_ids {
                    found.undone.remove(&id);
                }
            }
            _ => {}
        }
    }
    Ok(found)
}

/// The text of one side, or why there is no text diff of it. A side too large to diff is refused before anything
/// is made of it.
fn text(bytes: Option<&[u8]>) -> Result<&str, &'static str> {
    match bytes {
        None => Ok(""),
        Some(b) if b.len() > MAX_DIFF_INPUT_BYTES => Err("too_large"),
        Some(b) if b.contains(&0) => Err("binary"),
        Some(b) if b.iter().filter(|c| **c == b'\n').count() > MAX_DIFF_INPUT_LINES => Err("too_large"),
        Some(b) => std::str::from_utf8(b).map_err(|_| "binary"),
    }
}

/// One change as the answer gives it, and whether it carries a diff.
fn change(cp: &FileCheckpoint, path: String, found: &Recorded, diff: bool, omitted_diffs: &mut usize) -> Value {
    let mut out = Map::new();
    out.insert("checkpoint_id".into(), json!(cp.id));
    out.insert("node_id".into(), json!(cp.node_id));
    if let Some(turn) = &cp.turn_id {
        out.insert("turn_id".into(), json!(turn));
    }
    if let Some(call) = found.calls.get(&cp.node_id).and_then(|c| safe_call_id(c)) {
        out.insert("tool_call_id".into(), json!(call));
    }
    out.insert("tool".into(), json!(cp.tool));
    let decoded = |s: &Option<crate::checkpoints::FileSnapshot>| s.as_ref().map(|s| s.decode_bytes());
    let (before, after) = (decoded(&cp.before), decoded(&cp.after));
    let captured = cp.skipped_reason.is_none() && !matches!(before, Some(Err(_))) && !matches!(after, Some(Err(_)));
    let (before, after) = (before.and_then(Result::ok), after.and_then(Result::ok));
    let kind = match (captured, &before, &after) {
        (false, _, _) => "not_captured",
        (true, None, Some(_)) => "created",
        (true, Some(_), None) => "deleted",
        (true, Some(b), Some(a)) if b != a => "modified",
        _ => "unchanged",
    };
    out.insert("path".into(), json!(path));
    out.insert("kind".into(), json!(kind));
    if captured {
        if let Some(b) = &before {
            out.insert("before_bytes".into(), json!(b.len()));
        }
        if let Some(a) = &after {
            out.insert("after_bytes".into(), json!(a.len()));
        }
    }
    out.insert("undone".into(), json!(found.undone.contains(&cp.id)));
    out.insert("at".into(), json!(cp.timestamp.to_rfc3339_opts(chrono::SecondsFormat::Millis, true)));
    if diff {
        let made = if !captured {
            Err("not_captured")
        } else {
            text(before.as_deref()).and_then(|b| text(after.as_deref()).map(|a| (b, a))).and_then(|(b, a)| {
                let unified = similar::TextDiff::from_lines(b, a)
                    .unified_diff()
                    .context_radius(3)
                    .header(&format!("a/{path}"), &format!("b/{path}"))
                    .to_string();
                let size = serde_json::to_string(&unified).map_or(usize::MAX, |s| s.len());
                if size > MAX_DIFF_BYTES { Err("too_large") } else { Ok(unified) }
            })
        };
        match made {
            Ok(unified) => {
                out.insert("diff".into(), json!(unified));
            }
            Err(why) => {
                out.insert("diff_omitted".into(), json!(why));
                *omitted_diffs += 1;
            }
        }
    }
    Value::Object(out)
}

fn size(v: &Value) -> usize {
    serde_json::to_string(v).map_or(usize::MAX, |s| s.len())
}

/// The answer, within [`MAX_OUTPUT_BYTES`] as JSON text.
pub fn report(ask: &Ask) -> Result<Value, Failure> {
    let Some(id) = ask.session_id else {
        return Err(failure("usage", "name the session: deshi changes --session-id ID"));
    };
    if !valid_session_id(id) {
        return Err(failure("invalid_session_id", "a session id is letters, digits, - and _, 128 at most, a letter or digit first"));
    }
    let path = crate::session::existing_session_file(ask.cwd, ask.session_dir, id)
        .map_err(|e| failure("unreadable", e.to_string()))?
        .ok_or_else(|| failure("session_not_found", format!("no session {id} for {}", ask.cwd.display())))?;
    let found = read(&path)?;
    let workspace = ask.cwd.display().to_string();
    match found.cwd.as_deref() {
        None => return Err(failure("unreadable", format!("{} has no session header", path.display()))),
        Some(cwd) if cwd != workspace => {
            return Err(failure("workspace_mismatch", format!("session {id} belongs to another workspace")));
        }
        Some(_) => {}
    }
    let (mut unsafe_paths, mut over_limit, mut diffs) = (0usize, 0usize, 0usize);
    // Room for the envelope with counts of any size.
    let envelope = json!({ "schema": SCHEMA, "session_id": id, "changes": [],
                           "omitted": { "unsafe_paths": u64::MAX, "changes_over_limit": u64::MAX, "diffs": u64::MAX } });
    let mut used = size(&envelope);
    let mut changes = Vec::new();
    for (at, cp) in found.checkpoints.iter().enumerate() {
        let Some(path) = crate::dojo::relative_to(ask.cwd, &ask.cwd.join(&cp.path)) else {
            unsafe_paths += 1;
            continue;
        };
        let mut entry = change(cp, path, &found, ask.diff, &mut diffs);
        if used + size(&entry) + 1 > JSON_BUDGET
            && let Some(map) = entry.as_object_mut()
            && map.remove("diff").is_some()
        {
            map.insert("diff_omitted".into(), json!("output_limit"));
            diffs += 1;
        }
        if used + size(&entry) + 1 > JSON_BUDGET {
            let left = found.checkpoints[at..].iter();
            over_limit = left.filter(|c| crate::dojo::relative_to(ask.cwd, &ask.cwd.join(&c.path)).is_some()).count();
            unsafe_paths += found.checkpoints.len() - at - over_limit;
            break;
        }
        used += size(&entry) + 1;
        changes.push(entry);
    }
    Ok(json!({
        "schema": SCHEMA,
        "session_id": id,
        "changes": changes,
        "omitted": { "unsafe_paths": unsafe_paths, "changes_over_limit": over_limit, "diffs": diffs },
    }))
}

/// `deshi changes`: what to print, whether it goes to standard error, and the exit code.
pub fn run(ask: &Ask, json_out: bool) -> (String, bool, i32) {
    if ask.diff && !json_out {
        let e = failure("usage", "--diff is only given with --json");
        return (format!("deshi changes: {}\n", e.message), true, 1);
    }
    match (report(ask), json_out) {
        (Ok(v), true) => (format!("{v}\n"), false, 0),
        (Ok(v), false) => {
            let mut out = String::new();
            for c in v["changes"].as_array().into_iter().flatten() {
                let undone = if c["undone"] == json!(true) { " (undone)" } else { "" };
                out += &format!("{} {}{undone}\n", c["kind"].as_str().unwrap_or(""), c["path"].as_str().unwrap_or(""));
            }
            let skipped = v["omitted"]["unsafe_paths"].as_u64().unwrap_or(0) + v["omitted"]["changes_over_limit"].as_u64().unwrap_or(0);
            if skipped > 0 {
                out += &format!("{skipped} more not shown\n");
            }
            if out.is_empty() {
                out = "no file changes recorded\n".into();
            }
            (out, false, 0)
        }
        (Err(e), true) => (format!("{}\n", json!({ "schema": SCHEMA, "error": { "code": e.code, "message": e.message } })), false, 1),
        (Err(e), false) => (format!("deshi changes: {}\n", e.message), true, 1),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::checkpoints::FileSnapshot;
    use crate::runner::ChatMessage;
    use crate::session::SessionStore;
    use std::io::Write;
    use std::path::PathBuf;

    struct Session {
        _root: tempfile::TempDir,
        work: PathBuf,
        dir: PathBuf,
        store: SessionStore,
    }

    fn session() -> Session {
        let root = tempfile::tempdir().unwrap();
        let (work, dir) = (root.path().join("work"), root.path().join("sessions"));
        std::fs::create_dir_all(&work).unwrap();
        let store = SessionStore::create_in(&work, Some(&dir), "example-model", "http://127.0.0.1:9/v1").unwrap();
        Session { _root: root, work, dir, store }
    }

    impl Session {
        fn ask(&self, diff: bool) -> Ask<'_> {
            Ask { cwd: &self.work, session_dir: Some(&self.dir), session_id: Some(&self.store.id), diff }
        }

        /// A tool result for `call`, and a checkpoint on it.
        fn change(&mut self, call: &str, path: &str, before: Option<&[u8]>, after: Option<&[u8]>) -> String {
            let node = self.store.append_message(&ChatMessage::tool_result(call, "write", "ok"));
            let id = format!("cp-{}", self.store.checkpoints.len() + 1);
            self.store.append_checkpoint(FileCheckpoint {
                id: id.clone(),
                node_id: node,
                turn_id: Some("turn-1".into()),
                tool: "write".into(),
                path: path.into(),
                before: before.map(|b| FileSnapshot::from_bytes(b, None)),
                after: after.map(|b| FileSnapshot::from_bytes(b, None)),
                skipped_reason: None,
                timestamp: chrono::Utc::now(),
            });
            id
        }

        fn file(&self) -> PathBuf {
            self.store.path.clone().unwrap()
        }
    }

    #[test]
    fn each_recorded_change_is_named_with_what_the_session_holds() {
        let mut s = session();
        let modified = s.change("call_1", "src/a.rs", Some(b"one\n"), Some(b"two\n"));
        s.change("call_2", "src/new.rs", None, Some(b"fresh\n"));
        s.change("bad id!", "gone.txt", Some(b"old\n"), None);
        s.change("call_4", "logo.png", Some(b"\x89PNG\0a"), Some(b"\x89PNG\0b"));
        let absolute = s.work.join("abs.rs").display().to_string();
        s.change("call_5", &absolute, Some(b"x\n"), Some(b"x\n"));
        s.change("call_6", "../outside.rs", None, Some(b"x"));
        s.change("call_7", "/etc/elsewhere", None, Some(b"x"));
        let node = s.store.append_message(&ChatMessage::tool_result("call_8", "edit", "ok"));
        s.store.append_checkpoint(FileCheckpoint {
            id: "cp-skip".into(), node_id: node, turn_id: None, tool: "edit".into(), path: "big.bin".into(),
            before: None, after: None, skipped_reason: Some("too large".into()), timestamp: chrono::Utc::now(),
        });
        s.store.record_checkpoint_undo(std::slice::from_ref(&modified));

        let v = report(&s.ask(true)).unwrap();
        assert_eq!((&v["schema"], &v["session_id"]), (&json!(SCHEMA), &json!(s.store.id)));
        assert_eq!(v["omitted"], json!({ "unsafe_paths": 2, "changes_over_limit": 0, "diffs": 2 }));
        let c = v["changes"].as_array().unwrap();
        let pick = |p: &str| c.iter().find(|c| c["path"] == json!(p)).unwrap_or_else(|| panic!("{p}: {v}"));
        let a = pick("src/a.rs");
        assert_eq!((&a["kind"], &a["undone"], &a["tool_call_id"], &a["turn_id"]), (&json!("modified"), &json!(true), &json!("call_1"), &json!("turn-1")));
        assert_eq!((&a["before_bytes"], &a["after_bytes"]), (&json!(4), &json!(4)));
        let diff = a["diff"].as_str().unwrap();
        assert!(diff.contains("--- a/src/a.rs") && diff.contains("-one") && diff.contains("+two"), "{diff}");
        assert_eq!((&pick("src/new.rs")["kind"], &pick("src/new.rs")["undone"]), (&json!("created"), &json!(false)));
        assert!(pick("src/new.rs").get("before_bytes").is_none());
        let gone = pick("gone.txt");
        assert_eq!(gone["kind"], json!("deleted"));
        assert!(gone.get("tool_call_id").is_none(), "an id that is no plain token is left out");
        assert_eq!((&pick("logo.png")["kind"], &pick("logo.png")["diff_omitted"]), (&json!("modified"), &json!("binary")));
        assert!(pick("logo.png").get("diff").is_none());
        assert_eq!(pick("abs.rs")["kind"], json!("unchanged"));
        let skipped = pick("big.bin");
        assert_eq!((&skipped["kind"], &skipped["diff_omitted"]), (&json!("not_captured"), &json!("not_captured")));
        // Nothing of the commands or the transcript: the tool results' text never appears.
        assert!(!v.to_string().contains("\"ok\""));
        // Without --diff, no diff at all.
        let plain = report(&s.ask(false)).unwrap();
        assert!(plain["changes"].as_array().unwrap().iter().all(|c| c.get("diff").is_none() && c.get("diff_omitted").is_none()));
        assert_eq!(plain["omitted"]["diffs"], json!(0));
    }

    #[test]
    fn a_line_still_being_written_is_not_read() {
        let mut s = session();
        s.change("call_1", "a.rs", None, Some(b"a\n"));
        let before = report(&s.ask(true)).unwrap();
        let mut f = std::fs::OpenOptions::new().append(true).open(s.file()).unwrap();
        // An undo marker that is complete but for its newline, and then half of a checkpoint.
        write!(f, "{}", json!({ "type": "checkpoint_undo", "checkpoint_ids": ["cp-1"], "timestamp": "2026-01-01T00:00:00Z" })).unwrap();
        assert_eq!(report(&s.ask(true)).unwrap(), before);
        writeln!(f).unwrap();
        write!(f, "{{\"type\":\"checkpoint\",\"checkpoint\":{{\"id\":\"cp-9\",\"node_id\":\"n\",\"tool\":\"write\",\"path\":\"b.rs\"").unwrap();
        let after = report(&s.ask(true)).unwrap();
        assert_eq!(after["changes"].as_array().unwrap().len(), 1);
        assert_eq!(after["changes"][0]["undone"], json!(true), "the finished line counts");
    }

    #[test]
    fn a_missing_foreign_or_unnamed_session_is_not_an_empty_one() {
        let s = session();
        assert_eq!(report(&s.ask(false)).unwrap()["changes"], json!([]), "a session with no change is a valid empty answer");
        let code = |ask: Ask| report(&ask).unwrap_err().code;
        assert_eq!(code(Ask { session_id: None, ..s.ask(false) }), "usage");
        for bad in ["", "-x", "../x", "a/b", "a.b", "a b", &"a".repeat(129)] {
            assert_eq!(code(Ask { session_id: Some(bad), ..s.ask(false) }), "invalid_session_id", "{bad:?}");
        }
        for good in ["0123456789ab", "11111111-1111-4111-8111-111111111111", "worker", "A_b-1"] {
            assert!(valid_session_id(good), "{good}");
        }
        assert_eq!(code(Ask { session_id: Some("abcdef012345"), ..s.ask(false) }), "session_not_found");
        let other = s.work.with_file_name("other");
        std::fs::create_dir_all(&other).unwrap();
        assert_eq!(code(Ask { cwd: &other, ..s.ask(false) }), "workspace_mismatch");
        // A link in the place of the session file is not followed.
        let linked = s.dir.join("linked.jsonl");
        std::os::unix::fs::symlink(s.file(), &linked).unwrap();
        assert_eq!(code(Ask { session_id: Some("linked"), ..s.ask(false) }), "unreadable");
        // A file with no header says nothing of its workspace.
        std::fs::write(s.dir.join("headless.jsonl"), "not json\n").unwrap();
        assert_eq!(code(Ask { session_id: Some("headless"), ..s.ask(false) }), "unreadable");
    }

    #[test]
    fn diffs_and_the_whole_answer_stay_within_their_limits() {
        let mut s = session();
        let big = "line of text\n".repeat(2000);
        s.change("c1", "huge.txt", None, Some(big.as_bytes()));
        let medium = "x".repeat(70) + "\n";
        for i in 0..40 {
            s.change("c", &format!("m{i}.txt"), None, Some(medium.repeat(200).as_bytes()));
        }
        let v = report(&s.ask(true)).unwrap();
        assert!(v.to_string().len() <= MAX_OUTPUT_BYTES, "{}", v.to_string().len());
        let (printed, _, _) = run(&s.ask(true), true);
        assert!(printed.len() <= MAX_OUTPUT_BYTES, "{}", printed.len());
        let c = v["changes"].as_array().unwrap();
        assert_eq!(c[0]["diff_omitted"], json!("too_large"));
        assert!(c.iter().filter_map(|c| c["diff"].as_str()).all(|d| serde_json::to_string(d).unwrap().len() <= MAX_DIFF_BYTES));
        assert!(c.iter().any(|c| c["diff_omitted"] == json!("output_limit")));
        let counted = c.iter().filter(|c| c.get("diff_omitted").is_some()).count() as u64;
        assert_eq!(v["omitted"]["diffs"].as_u64(), Some(counted));
        assert_eq!(c.len() as u64 + v["omitted"]["changes_over_limit"].as_u64().unwrap(), 41);
    }

    #[test]
    fn changes_past_the_limit_are_counted_and_never_cut_in_half() {
        let mut s = session();
        for i in 0..1400 {
            s.change("c", &format!("dir/file-{i:04}.txt"), None, Some(b"x\n"));
        }
        s.change("c", "../outside.txt", None, Some(b"x"));
        let v = report(&s.ask(false)).unwrap();
        let text = v.to_string();
        assert!(text.len() <= MAX_OUTPUT_BYTES, "{}", text.len());
        // As printed, with its newline, within what Dojo reads.
        let (printed, _, code) = run(&s.ask(false), true);
        assert!(code == 0 && printed.len() <= MAX_OUTPUT_BYTES, "{}", printed.len());
        let shown = v["changes"].as_array().unwrap().len() as u64;
        let over = v["omitted"]["changes_over_limit"].as_u64().unwrap();
        assert!(over > 0 && shown + over == 1400, "{shown} + {over}");
        assert_eq!(v["omitted"]["unsafe_paths"], json!(1));
        // The changes that are shown are the first ones, in the session's order.
        assert_eq!(v["changes"][0]["path"], json!("dir/file-0000.txt"));
        assert_eq!(v["changes"][shown as usize - 1]["path"], json!(format!("dir/file-{:04}.txt", shown - 1)));
    }

    #[test]
    fn only_a_regular_file_under_its_own_name_is_read() {
        let s = session();
        let code = |id: &str| report(&Ask { session_id: Some(id), ..s.ask(false) }).unwrap_err().code;
        // A pipe in the place of a session holds nobody up, and a link is not followed.
        let fifo = s.dir.join("pipe.jsonl");
        assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
        assert_eq!(code("pipe"), "unreadable");
        assert!(crate::session::open_regular_no_follow(&fifo).is_err());
        std::os::unix::fs::symlink(s.file(), s.dir.join("link.jsonl")).unwrap();
        assert!(crate::session::open_regular_no_follow(&s.dir.join("link.jsonl")).is_err());
        assert!(crate::session::open_regular_no_follow(&s.file()).is_ok());
        // A folder that cannot be looked into is an error, not a session that is not there.
        use std::os::unix::fs::PermissionsExt;
        let closed = s.dir.with_file_name("closed");
        std::fs::create_dir(&closed).unwrap();
        std::fs::set_permissions(&closed, std::fs::Permissions::from_mode(0o000)).unwrap();
        let shut = report(&Ask { session_dir: Some(&closed), ..s.ask(false) });
        std::fs::set_permissions(&closed, std::fs::Permissions::from_mode(0o700)).unwrap();
        if nix_euid_is_root() {
            return;
        }
        assert_eq!(shut.unwrap_err().code, "unreadable");
    }

    fn nix_euid_is_root() -> bool {
        // SAFETY: geteuid has no preconditions.
        unsafe { libc::geteuid() == 0 }
    }

    #[test]
    fn a_side_too_large_is_not_diffed() {
        let mut s = session();
        let wide = vec![b'a'; MAX_DIFF_INPUT_BYTES + 1];
        let tall = "x\n".repeat(MAX_DIFF_INPUT_LINES + 1);
        s.change("c1", "wide.txt", None, Some(&wide));
        s.change("c2", "tall.txt", Some(tall.as_bytes()), Some(b"x\n"));
        let v = report(&s.ask(true)).unwrap();
        for c in v["changes"].as_array().unwrap() {
            assert_eq!(c["diff_omitted"], json!("too_large"), "{c}");
        }
    }

    #[test]
    fn a_line_past_its_limit_is_passed_over_whole() {
        let mut reader = std::io::Cursor::new(b"short\nthis line is far too long\nnext\npartial".to_vec());
        let mut raw = Vec::new();
        let mut seen = vec![];
        while next_line_within(&mut reader, &mut raw, 12).unwrap() {
            seen.push(String::from_utf8(raw.clone()).unwrap());
        }
        assert_eq!(seen, ["short\n", "", "next\n"]);
    }

    #[test]
    fn the_command_says_where_its_answer_goes() {
        let mut s = session();
        s.change("call_1", "a.rs", Some(b"1\n"), Some(b"2\n"));
        let (out, err, code) = run(&s.ask(false), false);
        assert_eq!((out.as_str(), err, code), ("modified a.rs\n", false, 0));
        let (out, err, code) = run(&s.ask(true), true);
        assert!(out.starts_with("{\"changes\":[") && out.ends_with("}\n") && !err && code == 0, "{out}");
        assert_eq!(out.lines().count(), 1);
        let (out, err, code) = run(&s.ask(true), false);
        assert!(err && code == 1 && out.contains("--diff"));
        let (out, err, code) = run(&Ask { session_id: Some("abcdef012345"), ..s.ask(false) }, true);
        let e: Value = serde_json::from_str(&out).unwrap();
        assert_eq!((e["schema"].as_str(), e["error"]["code"].as_str(), err, code), (Some(SCHEMA), Some("session_not_found"), false, 1));
        let files = |d: &Path| std::fs::read_dir(d).unwrap().count();
        let (sessions, work) = (files(&s.dir), files(&s.work));
        let _ = run(&s.ask(true), true);
        assert_eq!((files(&s.dir), files(&s.work)), (sessions, work), "nothing is written");
    }
}
