//! A home folder of its own for each test, with a Runner installed in it.
#![allow(dead_code)]
pub mod guard;
use dojo_runner::contract::*;
use dojo_runner::limits::Limits;
use dojo_runner::releases::Source;
use dojo_runner::setup::Paths;
use dojo_runner::supervisor::{Outside, Supervisor};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU16, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const DOJO_RUNNER: &str = env!("CARGO_BIN_EXE_dojo-runner");

pub fn fake_runner() -> PathBuf {
    let p = Path::new(DOJO_RUNNER).with_file_name("examples").join("fake-runner");
    assert!(p.is_file(), "no {}: run a plain `cargo test`, which builds the examples", p.display());
    p
}

/// The children of a process that are there, also those that ended and that it has not collected: the number and
/// the command line of each. This form of `ps` is the same on Linux and macOS. There `pgrep -a` means something
/// else, and what follows the first `=` in one `-o` is all heading, so each column has an `-o` of its own.
pub fn children(parent: &str) -> Vec<(String, String)> {
    let o = guard::output(guard::tool("ps").args(["-A", "-ww", "-o", "pid=", "-o", "ppid=", "-o", "command="]));
    children_in(&String::from_utf8_lossy(&o.stdout), o.status.success(), parent).unwrap_or_else(|e| panic!("{e}"))
}

/// The error has nothing of the list in it: there are the command lines of everybody's programs, with whatever
/// was given to them, and what a test prints is sent to other people.
pub fn children_in(all: &str, went_well: bool, parent: &str) -> Result<Vec<(String, String)>, String> {
    let itself = std::process::id().to_string();
    let mut seen_itself = false;
    let its = all.lines().filter_map(|l| {
        let (pid, rest) = l.trim().split_once(char::is_whitespace)?;
        let (of, what) = rest.trim().split_once(char::is_whitespace).unwrap_or((rest.trim(), ""));
        seen_itself |= pid == itself;
        (of == parent).then(|| (pid.to_string(), what.trim().to_string()))
    });
    let its: Vec<_> = its.collect();
    if went_well && seen_itself {
        return Ok(its);
    }
    let (lines, found) = (all.lines().count(), its.len());
    Err(format!(
        "ps does not say what runs. It ended well: {went_well}. This test is in its list: {seen_itself}. The list has {lines} lines, {found} \
         of them for children of {parent}"
    ))
}

/// What a test that was asked for needs from whoever asked. Without it, it fails.
pub fn needs(name: &str) -> std::ffi::OsString {
    std::env::var_os(name).unwrap_or_else(|| panic!("this test needs {name}"))
}

pub struct Home {
    pub dir: tempfile::TempDir,
    pub paths: Paths,
    pub limits: Limits,
    pub source: Source,
}

impl Home {
    pub fn new() -> Self {
        Self::with_runner(&fake_runner())
    }

    pub fn with_runner(runner: &Path) -> Self {
        // Twenty ports for each home, so that tests side by side do not meet. Outside the range Linux hands out.
        static NEXT: AtomicU16 = AtomicU16::new(0);
        let first = 21_000 + (std::process::id() % 500) as u16 * 20 + NEXT.fetch_add(20, SeqCst) % 1_000;
        let dir = guard::new_home();
        let paths = Paths { runner: dir.path().join(".dojo/runner-control"), run: dir.path().join(".dojo/run") };
        paths.prepare().unwrap();
        std::fs::create_dir_all(paths.profiles()).unwrap();
        let version = paths.versions().join("1.25.1");
        std::fs::create_dir_all(&version).unwrap();
        std::fs::copy(runner, version.join("runner")).unwrap();
        for p in [&paths.run, &paths.logs(), &paths.profiles(), &version.join("runner")] {
            guard::made(dir.path(), p);
        }
        let limits = Limits { ports_managed: first..=first + 9, health_poll_serving: Duration::from_millis(200), ..Limits::default() };
        // Nothing here asks the real release page by accident.
        let source = Source { base: "http://127.0.0.1:9".into(), repository: "owner/runner".into(), digests: Default::default() };
        Self { dir, paths, limits, source }
    }

    /// A profile `name` whose model is a file that tells the fake Runner how to behave.
    pub fn profile(&self, name: &str, how: Value, server: Value) -> PathBuf {
        let model = self.dir.path().join(format!("{name}.gguf"));
        std::fs::write(&model, how.to_string()).unwrap();
        self.made(&model);
        self.profile_for(name, &model, server);
        model
    }

    pub fn profile_for(&self, name: &str, model: &Path, server: Value) {
        let p = json!({"schema": "dojo.runner.profile.v1", "profile_id": name, "model": {"path": model}, "server": server});
        let file = self.paths.profiles().join(format!("{name}.json"));
        std::fs::write(&file, p.to_string()).unwrap();
        self.made(&file);
    }

    /// The test put this file into the home.
    pub fn made(&self, path: &Path) {
        guard::made(self.dir.path(), path);
    }

    pub fn outside(&self) -> Outside {
        Outside {
            runner: self.source.clone(),
            around: guard::env(self.dir.path(), &self.paths.run),
            memory: dojo_runner::supervisor::MemoryProbe::none(),
            host: dojo_runner::telemetry::HostProbe::none(),
            // Nothing here asks the real Hub by accident either.
            hub: dojo_runner::hub::Hub { base: "http://127.0.0.1:9".into() },
        }
    }

    pub fn supervisor(&self) -> Arc<Supervisor> {
        guard::clear(self.dir.path());
        assert!(self.paths.run.starts_with(self.dir.path()) && self.paths.runner.starts_with(self.dir.path()));
        Supervisor::new(self.paths.clone(), DOJO_RUNNER.into(), self.limits.clone(), self.outside())
    }
}

pub fn instance(s: &Supervisor, name: &str) -> Instance {
    s.instances().unwrap().into_iter().find(|i| i.name == name).unwrap_or_else(|| panic!("no instance {name}"))
}

pub fn done(s: &Supervisor, op: &Operation) -> Operation {
    s.operation(&op.operation_id, true).unwrap()
}

/// Start and wait for it to serve.
pub fn serving(s: &Arc<Supervisor>, name: &str) -> Instance {
    serving_as(s, name, name)
}

pub fn serving_as(s: &Arc<Supervisor>, name: &str, profile: &str) -> Instance {
    let op = done(s, &s.start(name, Some(profile), None, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    instance(s, name)
}

pub fn until(what: &str, limit: Duration, mut is: impl FnMut() -> bool) {
    let end = Instant::now() + limit;
    while !is() {
        assert!(Instant::now() < end, "not in {limit:?}: {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

pub fn get(port: u16, path: &str) -> String {
    let addr = ([127, 0, 0, 1], port).into();
    let r = dojo_runner::http::request(addr, "GET", path, Duration::from_secs(30)).unwrap();
    String::from_utf8(r.body).unwrap()
}

/// A turn of so many milliseconds on another thread. Its reply says whether it ended by itself.
pub fn turn(port: u16, ms: u32) -> std::thread::JoinHandle<Result<String, String>> {
    let t = std::thread::spawn(move || {
        let addr = ([127, 0, 0, 1], port).into();
        dojo_runner::http::request(addr, "GET", &format!("/turn?{ms}"), Duration::from_secs(30))
            .map(|r| String::from_utf8(r.body).unwrap())
            .map_err(|e| e.to_string())
    });
    until("the turn runs", Duration::from_secs(5), || !get(port, "/health").contains("\"active_requests\":0"));
    t
}

/// A server somebody else started. It ends with the test, also when the test fails: one that stayed would keep
/// the test's output open, and whoever reads that would wait for good.
pub struct Theirs(pub std::process::Child);

impl Theirs {
    pub fn start(port: u16, model: &Path) -> Self {
        // It writes its environment there, for a test to look at.
        guard::made(model.parent().unwrap(), &model.with_extension("gguf.env"));
        let mut c = guard::tool(fake_runner());
        c.args(["--serve", "--port", &port.to_string(), "-m"]).arg(model);
        Self(dojo_runner::process::spawn(&mut c).unwrap())
    }
    pub fn pid(&self) -> u32 {
        self.0.id()
    }
    pub fn lives(&mut self) -> bool {
        self.0.try_wait().unwrap().is_none()
    }
}

impl Drop for Theirs {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

pub fn alive(pid: u32) -> bool {
    dojo_runner::process::alive(pid)
}

#[derive(Clone)]
pub enum Served {
    Whole(Vec<u8>),
    /// So many bytes of the whole, and then the connection ends.
    Cut(Vec<u8>, usize),
    /// So many bytes of the whole, and then nothing.
    Stalled(Vec<u8>, usize),
}

pub type Files = Arc<Mutex<BTreeMap<String, Served>>>;

/// Answers as GitHub does: a file is a redirect to another address, and `latest` is one to the newest tag.
pub struct Mirror {
    pub base: String,
    pub files: Files,
    pub asked: Arc<Mutex<Vec<String>>>,
}

impl Mirror {
    pub fn new() -> Self {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", l.local_addr().unwrap());
        let (files, asked) = (Files::default(), Arc::<Mutex<Vec<String>>>::default());
        let (f, a) = (files.clone(), asked.clone());
        std::thread::spawn(move || {
            for s in l.incoming().flatten() {
                let (f, a) = (f.clone(), a.clone());
                std::thread::spawn(move || serve(s, &f, &a));
            }
        });
        Self { base, files, asked }
    }
    pub fn source(&self) -> Source {
        Source { base: self.base.clone(), repository: "owner/runner".into(), digests: BTreeMap::new() }
    }
    pub fn put(&self, version: &str, name: &str, what: Served) {
        self.files.lock().unwrap().insert(format!("v{version}/{name}"), what);
    }
    /// A whole release of one file, and its digest.
    pub fn release_of(&self, version: &str, asset: &str, file: &[u8]) -> String {
        let digest = sha(file);
        self.put(version, asset, Served::Whole(file.into()));
        self.put(version, "SHA256SUMS", Served::Whole(format!("{digest}  {asset}\n{}  NOTICE\n", "0".repeat(64)).into_bytes()));
        digest
    }
    pub fn times(&self, name: &str) -> usize {
        self.asked.lock().unwrap().iter().filter(|p| p.contains("/cdn/") && p.ends_with(name)).count()
    }
}

fn serve(mut s: std::net::TcpStream, files: &Files, asked: &Mutex<Vec<String>>) {
    let mut lines = BufReader::new(s.try_clone().unwrap()).lines();
    let path = lines.next().unwrap().unwrap().split(' ').nth(1).unwrap().to_string();
    while lines.next().is_some_and(|l| l.is_ok_and(|l| !l.is_empty())) {}
    asked.lock().unwrap().push(path.clone());
    let to = |s: &mut std::net::TcpStream, at: &str| {
        let _ = write!(s, "HTTP/1.1 302 Found\r\nLocation: {at}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    };
    if path.ends_with("/releases/latest") {
        let newest = files.lock().unwrap().keys().next_back().and_then(|k| k.split_once('/')).map(|(v, _)| v.to_string());
        return to(&mut s, &format!("/owner/runner/releases/tag/{}", newest.unwrap_or_default()));
    }
    if let Some((_, file)) = path.split_once("/releases/download/") {
        return to(&mut s, &format!("/cdn/{file}"));
    }
    let found = path.strip_prefix("/cdn/").and_then(|f| files.lock().unwrap().get(f).cloned());
    let (body, send) = match found {
        None => {
            let _ = write!(s, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        Some(Served::Whole(b)) => (b.clone(), b.len()),
        Some(Served::Cut(b, n)) => (b, n),
        Some(Served::Stalled(b, n)) => {
            let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", b.len());
            let _ = s.write_all(&b[..n]);
            std::thread::sleep(Duration::from_secs(60));
            return;
        }
    };
    let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
    let _ = s.write_all(&body[..send]);
}

pub fn sha(b: &[u8]) -> String {
    Sha256::digest(b).iter().map(|b| format!("{b:02x}")).collect()
}
