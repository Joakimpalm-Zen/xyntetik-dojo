//! Runner's output and the supervisor's own record of events.
use crate::contract::now;
use crate::limits::{LOG_TEXT_MAX, TAIL_LINES};
use crate::setup::{Open, open_own};
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

fn create(path: &Path) -> io::Result<File> {
    open_own(path, Open::Log)
}

/// One process's output: every line into its log file, the last ones kept for a failure.
pub struct Output {
    inner: Mutex<Inner>,
    closed: Condvar,
}

struct Inner {
    folder: PathBuf,
    stem: String,
    part: u32,
    file: Option<File>,
    written: u64,
    cap: u64,
    keep: usize,
    tail: VecDeque<String>,
    readers: usize,
}

impl Output {
    pub fn new(folder: &Path, cap: u64, keep: usize) -> io::Result<Arc<Self>> {
        std::fs::create_dir_all(folder)?;
        // A name that sorts by time and has no character a file system minds.
        let stem = run_after(now().chars().filter(|c| c.is_ascii_alphanumeric()).collect(), files(folder).last().map(|f| run_of(f)));
        let mut inner =
            Inner { folder: folder.into(), stem, part: 0, file: None, written: 0, cap, keep, tail: VecDeque::new(), readers: 0 };
        inner.next_file()?;
        Ok(Arc::new(Self { inner: Mutex::new(inner), closed: Condvar::new() }))
    }

    /// Read a pipe until it ends. Runner can block on a full pipe, so nothing but the end stops this: not a
    /// byte that is no UTF-8 (Runner prints file names as they are), and not a disk that is full.
    pub fn read(self: &Arc<Self>, pipe: impl Read + Send + 'static) {
        self.inner.lock().unwrap().readers += 1;
        let me = self.clone();
        std::thread::spawn(move || {
            let mut reader = BufReader::new(pipe);
            let mut line = Vec::new();
            loop {
                line.clear();
                match reader.by_ref().take(64 << 10).read_until(b'\n', &mut line) {
                    Ok(0) => break,
                    Ok(_) => me.inner.lock().unwrap().push(&line),
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                    Err(_) => break,
                }
            }
            me.inner.lock().unwrap().readers -= 1;
            me.closed.notify_all();
        });
    }

    /// Read the pipe to its end and keep none of it: `note` stands in the log and its tail in its place. For a
    /// program whose output may hold a value that must not be kept.
    pub fn discard(self: &Arc<Self>, pipe: impl Read + Send + 'static, note: &str) {
        let mut line = note.as_bytes().to_vec();
        line.push(b'\n');
        let mut g = self.inner.lock().unwrap();
        g.push(&line);
        g.readers += 1;
        drop(g);
        let me = self.clone();
        std::thread::spawn(move || {
            let mut pipe = pipe;
            let _ = io::copy(&mut pipe, &mut io::sink());
            me.inner.lock().unwrap().readers -= 1;
            me.closed.notify_all();
        });
    }

    /// Wait until the pipe has ended, so that the last line is there, or until the time is up: a process
    /// that Runner left behind can hold a pipe open.
    pub fn wait_closed(&self, limit: Duration) {
        let until = Instant::now() + limit;
        let mut g = self.inner.lock().unwrap();
        while g.readers > 0 {
            let Some(left) = until.checked_duration_since(Instant::now()) else { return };
            g = self.closed.wait_timeout(g, left).unwrap().0;
        }
    }

    pub fn tail(&self) -> Vec<String> {
        self.inner.lock().unwrap().tail.iter().cloned().collect()
    }
}

/// A name for a run that sorts after the last one's, also when the clock was set back since. The oldest logs are
/// removed and the newest is shown, and the names say which is which.
fn run_after(now: String, last: Option<String>) -> String {
    match last {
        Some(last) if now <= last => {
            let (time, n) = last.split_once('n').and_then(|(t, n)| Some((t, n.parse::<u32>().ok()?))).unwrap_or((&last, 0));
            format!("{time}n{:04}", n + 1)
        }
        _ => now,
    }
}

impl Inner {
    fn next_file(&mut self) -> io::Result<()> {
        self.part += 1;
        self.written = 0;
        self.file = None;
        self.file = Some(create(&self.folder.join(format!("{}-{:06}.log", self.stem, self.part)))?);
        let logs = files(&self.folder);
        for old in logs.iter().take(logs.len().saturating_sub(self.keep)) {
            let _ = std::fs::remove_file(old);
        }
        Ok(())
    }

    fn push(&mut self, raw: &[u8]) {
        let text = String::from_utf8_lossy(raw).trim_end_matches(['\n', '\r']).to_string();
        if self.tail.len() >= TAIL_LINES {
            self.tail.pop_front();
        }
        self.tail.push_back(text);
        if self.written + raw.len() as u64 > self.cap && self.written > 0 {
            let _ = self.next_file();
        }
        if let Some(f) = &mut self.file
            && f.write_all(raw).is_ok()
        {
            self.written += raw.len() as u64;
        }
    }
}

/// The log files of an instance, the oldest first: the parts of each run, one run after the other.
fn files(folder: &Path) -> Vec<PathBuf> {
    let mut all: Vec<_> = std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "log"))
        .collect();
    all.sort();
    all
}

/// The run a file belongs to: its name without the number of the part.
fn run_of(file: &Path) -> String {
    let stem = file.file_stem().unwrap_or_default().to_string_lossy();
    stem.rsplit_once('-').map_or(stem.to_string(), |(run, _)| run.to_string())
}

fn text(line: &[u8]) -> String {
    String::from_utf8_lossy(line).trim_end_matches(['\n', '\r']).to_string()
}

/// Some lines of one run.
#[derive(Debug, Default, PartialEq)]
pub struct Lines {
    /// None when there is no log yet.
    pub run: Option<String>,
    pub lines: Vec<String>,
    /// The run has earlier lines than these.
    pub more: bool,
}

/// Reads an instance's log from where it stands, over its parts and from one run to the next.
pub struct Cursor {
    folder: PathBuf,
    file: Option<PathBuf>,
    at: u64,
}

impl Cursor {
    /// The last lines of the newest run, and a cursor that stands behind them. Not of the run before: its last
    /// error would read as this one's.
    pub fn tail(folder: &Path, lines: usize) -> io::Result<(Self, Lines)> {
        let all = files(folder);
        let Some(newest) = all.last().cloned() else {
            return Ok((Self { folder: folder.into(), file: None, at: 0 }, Lines::default()));
        };
        let run = run_of(&newest);
        let mut me = Self { folder: folder.into(), file: Some(newest.clone()), at: 0 };
        let (mut found, mut size, mut more) = (VecDeque::new(), 0, false);
        'all: for f in all.iter().rev().take_while(|f| run_of(f) == run) {
            let mut log = open_own(f, Open::Look)?;
            let offset = log.metadata()?.len().saturating_sub((LOG_TEXT_MAX + 1) as u64);
            log.seek(SeekFrom::Start(offset))?;
            let mut raw = vec![];
            log.take((LOG_TEXT_MAX + 1) as u64).read_to_end(&mut raw)?;
            more |= offset > 0;
            // The last line may be half written. The cursor stays before it.
            let whole = raw.iter().rposition(|b| *b == b'\n').map_or(0, |n| n + 1);
            if *f == newest {
                me.at = offset + whole as u64;
            }
            for line in raw[..whole].split_inclusive(|b| *b == b'\n').rev() {
                if found.len() >= lines || size + line.len() > LOG_TEXT_MAX {
                    more = true;
                    break 'all;
                }
                size += line.len();
                found.push_front(text(line));
            }
        }
        Ok((me, Lines { run: Some(run), lines: found.into(), more }))
    }

    /// What has come since. Nothing when there is nothing new.
    pub fn news(&mut self) -> io::Result<Option<Lines>> {
        loop {
            let later = files(&self.folder).into_iter().find(|f| self.file.as_ref().is_none_or(|had| f > had));
            let mut raw = Vec::new();
            if let Some(file) = &self.file {
                match open_own(file, Open::Look) {
                    Ok(mut f) => {
                        f.seek(SeekFrom::Start(self.at))?;
                        f.take(LOG_TEXT_MAX as u64).read_to_end(&mut raw)?;
                    }
                    // Only the newest parts are kept, and a slow reader can be behind them.
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e),
                }
            }
            let whole = match raw.iter().rposition(|b| *b == b'\n') {
                Some(n) => n + 1,
                // Nothing more comes to a part that has a later one, and no line is longer than a read.
                None if later.is_some() || raw.len() >= LOG_TEXT_MAX => raw.len(),
                None => 0,
            };
            if whole > 0 {
                self.at += whole as u64;
                let lines = raw[..whole].split_inclusive(|b| *b == b'\n').map(text).collect();
                return Ok(Some(Lines { run: self.file.as_deref().map(run_of), lines, more: false }));
            }
            let Some(later) = later else { return Ok(None) };
            (self.file, self.at) = (Some(later), 0);
        }
    }
}

/// `events.jsonl`: one object for each change of state and each operation.
pub struct Events {
    path: PathBuf,
    cap: u64,
    lock: Mutex<()>,
}

impl Events {
    pub fn new(path: PathBuf, cap: u64) -> Self {
        Self { path, cap, lock: Mutex::new(()) }
    }

    /// A record that cannot be written stops nothing.
    pub fn write(&self, what: &str, data: Value) {
        let _one = self.lock.lock().unwrap();
        if std::fs::metadata(&self.path).is_ok_and(|m| m.len() > self.cap) {
            let _ = std::fs::rename(&self.path, self.path.with_extension("old.jsonl"));
        }
        if let Ok(mut f) = create(&self.path) {
            let _ = f.write_all(format!("{}\n", json!({"at": now(), "event": what, "data": data})).as_bytes());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_that_is_no_utf_8_does_not_end_the_reading() {
        let d = tempfile::tempdir().unwrap();
        let out = Output::new(d.path(), 1 << 20, 5).unwrap();
        out.read(io::Cursor::new(b"one\nbad \xff byte\nerror: three\n".to_vec()));
        out.wait_closed(Duration::from_secs(5));
        assert_eq!(out.tail(), ["one", "bad \u{fffd} byte", "error: three"]);
        let log = std::fs::read_dir(d.path()).unwrap().next().unwrap().unwrap().path();
        assert_eq!(std::fs::read(log).unwrap(), b"one\nbad \xff byte\nerror: three\n", "the file has the bytes as they came");
    }

    #[test]
    fn two_outputs_of_a_program_keep_their_order() {
        let d = tempfile::tempdir().unwrap();
        let out = Output::new(d.path(), 1 << 20, 5).unwrap();
        let mut c = crate::process::bare("sh");
        c.args(["-c", "i=0; while [ $i -lt 400 ]; do echo $i; echo $((i+1)) >&2; i=$((i+2)); done"]);
        let (mut child, written) = crate::process::spawn_piped(c).unwrap();
        out.read(written);
        child.wait().unwrap();
        out.wait_closed(Duration::from_secs(5));
        assert_eq!(out.inner.lock().unwrap().readers, 0, "the pipe ends with the program");
        let (_, l) = Cursor::tail(d.path(), 1000).unwrap();
        assert_eq!(l.lines, (0..400).map(|n| n.to_string()).collect::<Vec<_>>());
    }

    #[test]
    fn a_cursor_reads_every_line_once_over_parts_and_runs() {
        let d = tempfile::tempdir().unwrap();
        let (mut early, none) = Cursor::tail(d.path(), 10).unwrap();
        assert_eq!((none, early.news().unwrap()), (Lines::default(), None));
        let add = |name: &str, t: &[u8]| create(&d.path().join(name)).unwrap().write_all(t).unwrap();
        add("A-001.log", b"one\ntwo\n");
        add("A-002.log", b"three\nfo");
        let lines = |l: &[&str], run: &str, more| Lines { run: Some(run.into()), lines: l.iter().map(|s| s.to_string()).collect(), more };
        let (mut c, l) = Cursor::tail(d.path(), 2).unwrap();
        assert_eq!(l, lines(&["two", "three"], "A", true), "a half line is not given");
        assert_eq!(c.news().unwrap(), None);
        add("A-002.log", b"ur \xff\nfi");
        assert_eq!(c.news().unwrap().unwrap(), lines(&["four \u{fffd}"], "A", false));
        add("A-002.log", b"ve");
        add("B-001.log", b"six\n");
        assert_eq!(c.news().unwrap().unwrap(), lines(&["five"], "A", false), "its file is over, so the line is");
        assert_eq!(c.news().unwrap().unwrap(), lines(&["six"], "B", false));
        assert_eq!(c.news().unwrap(), None);
        assert_eq!(Cursor::tail(d.path(), 10).unwrap().1, lines(&["six"], "B", false), "not the run before");
        // One that came before there was a log, and one whose part is removed, go on with what is there.
        assert_eq!(early.news().unwrap().unwrap().lines, ["one", "two"]);
        std::fs::remove_file(d.path().join("A-001.log")).unwrap();
        std::fs::remove_file(d.path().join("A-002.log")).unwrap();
        assert_eq!(early.news().unwrap().unwrap().lines, ["six"]);
    }

    #[test]
    fn a_clock_that_is_set_back_hides_and_removes_no_new_log() {
        let d = tempfile::tempdir().unwrap();
        for n in 1..=3 {
            std::fs::write(d.path().join(format!("29991231T23595900{n}Z-001.log")), "old\n").unwrap();
        }
        let mut runs = vec![];
        for n in 0..12 {
            let out = Output::new(d.path(), 1 << 20, 3).unwrap();
            out.read(io::Cursor::new(format!("new {n}\n").into_bytes()));
            out.wait_closed(Duration::from_secs(5));
            let l = Cursor::tail(d.path(), 10).unwrap().1;
            assert_eq!(l.lines, [format!("new {n}")]);
            runs.push(l.run.unwrap());
        }
        assert!(runs.is_sorted() && files(d.path()).len() == 3, "{runs:?}");
        assert_eq!(run_after("B".into(), Some("A".into())), "B", "the clock is right again");
        // A long run: its thousandth part is newer than the one before.
        let mut i = Output::new(d.path(), 1, 3).unwrap().inner.lock().unwrap().part;
        assert_eq!(i, 1);
        let out = Output::new(d.path(), 1, 3).unwrap();
        let mut g = out.inner.lock().unwrap();
        g.part = 998;
        for _ in 0..3 {
            g.next_file().unwrap();
            i = g.part;
            assert!(files(d.path()).last().unwrap().to_string_lossy().contains(&i.to_string()), "part {i}");
        }
    }

    #[test]
    fn a_log_is_capped_and_its_newest_parts_are_kept() {
        let d = tempfile::tempdir().unwrap();
        let out = Output::new(d.path(), 100, 3).unwrap();
        let text: String = (0..100).map(|n| format!("line number {n:05}\n")).collect();
        out.read(io::Cursor::new(text.into_bytes()));
        out.wait_closed(Duration::from_secs(5));
        let mut files: Vec<_> = std::fs::read_dir(d.path()).unwrap().map(|e| e.unwrap().path()).collect();
        files.sort();
        assert_eq!(files.len(), 3);
        assert!(files.iter().all(|f| std::fs::metadata(f).unwrap().len() <= 100));
        assert!(std::fs::read_to_string(&files[2]).unwrap().ends_with("line number 00099\n"));
        assert_eq!(out.tail().len(), TAIL_LINES);
    }
}

#[test]
fn log_file_refuses_a_link() {
    let d = tempfile::tempdir().unwrap();
    let path = d.path().join("log");
    let other = d.path().join("other");
    std::os::unix::fs::symlink(&other, &path).unwrap();
    assert!(create(&path).is_err());
    assert!(!other.exists());
}
