//! A client of the supervisor: find it or start it, ask, read the answer.
use crate::contract::{ApiError, Code, SCHEMA};
use crate::limits::SAID_MAX;
use crate::server;
use crate::setup::{Open, Paths, end_of_own, open_own};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

pub struct Client {
    reader: BufReader<UnixStream>,
    ids: u64,
}

/// How long a client waits for a supervisor. Above the 12 seconds one may take to end its Runners, and above
/// the 5 it may wait at its start for those of the one before.
const PATIENCE: Duration = Duration::from_secs(20);
/// How long one that was started in vain may take to see it. Above the 1.2 seconds that it waits for the locks.
const IN_VAIN: Duration = Duration::from_secs(3);

/// Those that were started here, are not the one that answers, and have not ended: `started` has each one's
/// number, and a channel that closes at its end.
///
/// They have `IN_VAIN` for it together, since they end side by side, and never longer than `until`, the end of
/// all that this client waits. Nothing is sent to any of them: one may be the supervisor of somebody's Runners
/// by now, or become it.
fn still_there(started: &[(u32, Receiver<()>)], answers: &Value, until: Instant) -> Vec<u32> {
    let until = until.min(Instant::now() + IN_VAIN);
    // Nothing is ever sent. A closed channel is its end, and it is seen also when the time is over already.
    let stays =
        |ended: &Receiver<()>| ended.recv_timeout(until.saturating_duration_since(Instant::now())) == Err(RecvTimeoutError::Timeout);
    started.iter().filter(|(pid, ended)| *answers != json!(pid) && stays(ended)).map(|(pid, _)| *pid).collect()
}

fn pids(all: &[u32]) -> String {
    format!("pid {}", all.iter().map(u32::to_string).collect::<Vec<_>>().join(", "))
}

/// A supervisor answers. One that was started here beside it and has not ended may end a moment later, or take
/// the place of the one that answers when that one is ended. Which of the two is not known, so that is said, and
/// not that all is well.
fn in_vain_have_ended(started: &[(u32, Receiver<()>)], answers: &Value, until: Instant) -> Result<(), String> {
    let left = still_there(started, answers, until);
    if left.is_empty() {
        return Ok(());
    }
    let left = pids(&left);
    Err(format!(
        "a supervisor answers (pid {answers}). Started here in the same moment, and not ended in the time this waits: {left}. Whether \
         that ends by itself is not known: it may stay, and take the place of the first when that one is ended. Ask again, and if this \
         is said again, look at {left}"
    ))
}

/// What is said when this client gets no supervisor: `why`, and those it started that have not ended. One of
/// them may come up after this was said, and nobody has asked for it then.
fn gave_up(why: String, started: &[(u32, Receiver<()>)], until: Instant) -> String {
    let left = still_there(started, &Value::Null, until);
    if left.is_empty() {
        return why;
    }
    let (why, left) = (why.trim_end().trim_end_matches('.'), pids(&left));
    format!(
        "{why}. Started here, and not ended: {left}. Whether that comes up as a supervisor is not known. Look at {left} before asking again"
    )
}

impl Client {
    pub fn open(paths: &Paths) -> std::io::Result<Self> {
        Ok(Self { reader: BufReader::new(UnixStream::connect(paths.socket())?), ids: 0 })
    }

    /// The running supervisor, or a new one. One that is ending takes a connection and no work, so the first
    /// question is part of finding it.
    pub fn ensure(paths: &Paths, program: &Path) -> Result<Self, String> {
        Self::ensure_within(paths, program, PATIENCE)
    }

    pub fn ensure_within(paths: &Paths, program: &Path, patience: Duration) -> Result<Self, String> {
        Self::look(paths, Some(program), patience).map(|c| c.expect("without one, one is started"))
    }

    /// The running supervisor, or None. No new one, also when the one that ran ends in this moment.
    pub fn find(paths: &Paths) -> Result<Option<Self>, String> {
        Self::look(paths, None, PATIENCE)
    }

    fn look(paths: &Paths, program: Option<&Path>, patience: Duration) -> Result<Option<Self>, String> {
        if program.is_some() {
            paths.prepare()?;
        }
        let until = Instant::now() + patience;
        let mut tried: Option<Instant> = None;
        let mut wrong: Option<Instant> = None;
        // Those started here: each one's number, and a channel that closes when it has ended.
        let mut started = vec![];
        // Reuse a single worker across retries. A full socket queue may block connect.
        let (probe, requests) = std::sync::mpsc::channel::<Duration>();
        let (tx, rx) = std::sync::mpsc::channel();
        let its = paths.clone();
        std::thread::spawn(move || {
            for left in requests {
                let found = Self::open(&its).ok().and_then(|mut c| {
                    let stream = c.reader.get_ref();
                    stream.set_write_timeout(Some(left)).ok()?;
                    stream.set_read_timeout(Some(left)).ok()?;
                    let status = c.ask("status", json!({})).ok()?.ok()?;
                    c.reader.get_ref().set_read_timeout(None).ok()?;
                    c.reader.get_ref().set_write_timeout(None).ok()?;
                    Some((c, status))
                });
                if tx.send(found).is_err() {
                    break;
                }
            }
        });
        loop {
            // One that takes the connection and never answers would hold this up for good, and so would one that
            // answers a little at a time, or whose queue is full. So all of it has one end, on a thread that may
            // be left behind.
            let left = until.saturating_duration_since(Instant::now()).max(Duration::from_millis(100));
            probe.send(left).map_err(|_| "supervisor probe ended")?;
            let found = rx.recv_timeout(left).ok().flatten();
            // Looked at after the answer, when whoever gave it has written down who it is.
            if let Some(why) = server::mismatch(paths) {
                // It may be ending.
                if wrong.get_or_insert_with(Instant::now).elapsed() >= Duration::from_secs(1) {
                    return Err(gave_up(why, &started, until));
                }
                std::thread::sleep(Duration::from_millis(50));
                continue;
            }
            wrong = None;
            if let Some((c, status)) = found {
                // Another client's came first, and ours waits a moment for its lock. If the first one was ended in
                // that moment, ours would take its place, and nobody has asked for it any more.
                in_vain_have_ended(&started, &status["supervisor"]["pid"], until)?;
                return Ok(Some(c));
            }
            if program.is_none() && !server::is_taken(paths) {
                return Ok(None);
            }
            if Instant::now() >= until {
                let said = end_of_own(&paths.run.join("supervisor.err"), SAID_MAX);
                return Err(gave_up(format!("no supervisor could be reached or started. {}", said.trim()), &started, until));
            }
            if let Some(program) = program
                && tried.is_none_or(|t| t.elapsed() > Duration::from_secs(2))
            {
                tried = Some(Instant::now());
                // One that finds another at work ends, and it is waited for above.
                // What it says when it cannot start, for whoever gets none. Where that file is not Dojo's own, it is
                // not said anywhere.
                let err = open_own(&paths.run.join("supervisor.err"), Open::Append);
                let mut child = crate::process::spawn(
                    Command::new(program)
                        .arg("supervise")
                        .current_dir("/")
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(err.map_or_else(|_| Stdio::null(), Stdio::from)),
                )
                .map_err(|e| gave_up(format!("cannot start {}: {e}", program.display()), &started, until))?;
                // It outlives most that start it. The app can outlive it, and has to collect it then.
                let (running, ended) = std::sync::mpsc::channel();
                started.push((child.id(), ended));
                std::thread::spawn(move || {
                    let _ = child.wait();
                    drop(running);
                });
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn read_reply(&mut self, text: &mut String) -> std::io::Result<usize> {
        let n = self.reader.by_ref().take(crate::limits::LINE_MAX as u64).read_line(text)?;
        if n > 0 && !text.ends_with('\n') {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "incomplete or oversized supervisor reply"));
        }
        Ok(n)
    }

    /// Every message after the answer to the last request, until `each` says no or the supervisor ends.
    pub fn follow(&mut self, mut each: impl FnMut(Value) -> bool) -> std::io::Result<()> {
        loop {
            let mut text = String::new();
            if self.read_reply(&mut text)? == 0 || !each(serde_json::from_str(&text)?) {
                return Ok(());
            }
        }
    }

    pub fn ask(&mut self, op: &str, params: Value) -> std::io::Result<Result<Value, ApiError>> {
        self.ids += 1;
        let id = self.ids.to_string();
        let line = format!("{}\n", json!({"schema": SCHEMA, "id": id, "op": op, "params": params}));
        self.reader.get_mut().write_all(line.as_bytes())?;
        loop {
            let mut text = String::new();
            if self.read_reply(&mut text)? == 0 {
                return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "the supervisor ended"));
            }
            let mut v: Value = serde_json::from_str(&text)?;
            if v["id"] != json!(id) || v.get("ok").is_none() {
                continue;
            }
            return Ok(if v["ok"] == json!(true) {
                Ok(v["result"].take())
            } else {
                Err(serde_json::from_value(v["error"].take())
                    .unwrap_or_else(|e| ApiError::new(Code::Internal, format!("an answer this version cannot read: {e}"))))
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::channel;

    /// Three that were started in vain and do not end: nobody closes their channels. The client waits for all of
    /// them together no longer than it waits at all, and it does not say that all is well.
    #[test]
    fn those_started_in_vain_are_waited_for_within_the_clients_time_and_one_that_stays_is_said() {
        let (open, started): (Vec<_>, Vec<_>) = (0..3).map(|_| channel::<()>()).zip(101..).map(|((tx, rx), pid)| (tx, (pid, rx))).unzip();
        let began = Instant::now();
        let e = in_vain_have_ended(&started, &json!(7), began + Duration::from_millis(200)).expect_err("nobody knows that they ended");
        assert!(began.elapsed() < Duration::from_secs(1), "{:?}: longer than the client waits", began.elapsed());
        assert!(e.contains("pid 101, 102, 103") && e.contains("(pid 7)") && e.contains("not known"), "{e}");
        // One sentence after the other: where the text goes on in the next line of this file, no blanks come along.
        assert!(!e.contains("  ") && !e.contains('\n'), "{e:?}");
        // The time is over already. One that has not ended is said at once, and one that has is not.
        let began = Instant::now();
        assert!(in_vain_have_ended(&started, &json!(7), began).is_err() && began.elapsed() < Duration::from_millis(500));
        drop(open);
        assert_eq!(in_vain_have_ended(&started, &json!(7), began), Ok(()));
        // The one that answers is one of ours and goes on. It is not waited for.
        let (_open, rx) = channel::<()>();
        assert_eq!(in_vain_have_ended(&[(7, rx)], &json!(7), Instant::now() + Duration::from_secs(5)), Ok(()));
    }

    /// A client that gets no supervisor has started some. One of them may be about to come up when the client
    /// says that there is none. Those that have not ended are named with what went wrong, each of them, and
    /// they are waited for within the client's time and no longer.
    #[test]
    fn a_client_that_gives_up_names_those_it_started_that_have_not_ended() {
        let (open, mut started): (Vec<_>, Vec<_>) =
            (0..2).map(|_| channel::<()>()).zip(101..).map(|((tx, rx), pid)| (tx, (pid, rx))).unzip();
        started.push((103, channel::<()>().1));
        let began = Instant::now();
        let e = gave_up("there is none".into(), &started, began + Duration::from_millis(200));
        assert!(began.elapsed() < Duration::from_secs(1), "{:?}: longer than the client waits", began.elapsed());
        assert!(e.starts_with("there is none. ") && e.contains("pid 101, 102") && !e.contains("103") && e.contains("not known"), "{e}");
        assert!(!e.contains("  ") && !e.contains('\n'), "{e:?}");
        // The time is over, as it is when nobody answered until the end: they are named at once.
        let began = Instant::now();
        assert!(gave_up("there is none".into(), &started, began).contains("pid 101, 102") && began.elapsed() < Duration::from_millis(500));
        // All of them have ended: what went wrong is all there is to say.
        drop(open);
        assert_eq!(gave_up("there is none".into(), &started, Instant::now()), "there is none");
        assert_eq!(gave_up("there is none".into(), &[], Instant::now()), "there is none");
    }
}

#[test]
fn reject_oversized_reply_before_json_decoding() {
    let (a, mut b) = UnixStream::pair().unwrap();
    let mut client = Client { reader: BufReader::new(a), ids: 0 };
    let writer = std::thread::spawn(move || {
        let _ = b.write_all(&vec![b' '; crate::limits::LINE_MAX]);
        let _ = b.write_all(b"{}\n");
    });
    let err = client.follow(|_| false).unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
    writer.join().unwrap();
}
