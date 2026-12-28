//! Facts about processes: what this CPU can run, how one ended, and whether a pid is still the process it
//! was. Nothing is ever signalled on a pid alone.
//!
//! A Runner may be started from any thread, also one that ends: since 1.25.0 it watches the parent process
//! and no longer the thread that started it.
use crate::contract::{ApiError, Code};
use std::io::PipeReader;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// What Runner's x86_64 releases need (x86-64-v3). An arm64 build needs nothing this check can see.
pub fn missing_cpu_features() -> Vec<&'static str> {
    #[cfg(target_arch = "x86_64")]
    {
        let all = [
            ("avx", std::arch::is_x86_feature_detected!("avx")),
            ("avx2", std::arch::is_x86_feature_detected!("avx2")),
            ("bmi1", std::arch::is_x86_feature_detected!("bmi1")),
            ("bmi2", std::arch::is_x86_feature_detected!("bmi2")),
            ("f16c", std::arch::is_x86_feature_detected!("f16c")),
            ("fma", std::arch::is_x86_feature_detected!("fma")),
            ("lzcnt", std::arch::is_x86_feature_detected!("lzcnt")),
            ("movbe", std::arch::is_x86_feature_detected!("movbe")),
        ];
        all.iter().filter(|(_, has)| !has).map(|(name, _)| *name).collect()
    }
    #[cfg(not(target_arch = "x86_64"))]
    Vec::new()
}

/// Refuse on a processor that Runner's release cannot run on.
pub fn cpu_runs_runner() -> Result<(), ApiError> {
    let missing = missing_cpu_features();
    if missing.is_empty() {
        return Ok(());
    }
    let why = format!("this processor lacks {}, which Runner's x86_64 build needs (x86-64-v3)", missing.join(", "));
    Err(ApiError::new(Code::CpuUnsupported, why))
}

/// How a process ended, as its exit code or the signal that ended it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Ended {
    pub code: Option<i32>,
    pub signal: Option<i32>,
}

impl From<ExitStatus> for Ended {
    fn from(s: ExitStatus) -> Self {
        use std::os::unix::process::ExitStatusExt;
        Self { code: s.code(), signal: s.signal() }
    }
}

impl Ended {
    pub fn illegal_instruction(self) -> bool {
        self.signal == Some(4)
    }
}

impl std::fmt::Display for Ended {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match (self.code, self.signal) {
            (Some(c), _) => write!(f, "exit code {c}"),
            (None, Some(s)) => write!(f, "signal {s}"),
            (None, None) => write!(f, "an unknown end"),
        }
    }
}

static CHILDREN: Mutex<()> = Mutex::new(());

/// Hold off every start of a child. A child begins with a copy of all that is open here, and a port that is
/// being tried in that moment would look like a server's.
/// On macOS a socket is marked to be closed in children only after it is made, and a child in between would
/// keep it for good.
pub fn no_child_starts() -> MutexGuard<'static, ()> {
    CHILDREN.lock().unwrap_or_else(|e| e.into_inner())
}

/// Start a program. It returns when the child runs its own program, and every child is started here.
pub fn spawn(command: &mut Command) -> std::io::Result<Child> {
    let _only = no_child_starts();
    command.spawn()
}

/// Start a program with one pipe for all it writes. With a pipe for each of its two outputs, nobody could tell
/// afterwards which of two lines came first. The pipe ends when the program does: the command is dropped here,
/// and the writing ends that it holds with it.
pub fn spawn_piped(mut command: Command) -> std::io::Result<(Child, PipeReader)> {
    let _only = no_child_starts();
    let (reader, writer) = std::io::pipe()?;
    command.stdin(Stdio::null()).stdout(writer.try_clone()?).stderr(writer);
    Ok((command.spawn()?, reader))
}

/// Far above what any program says that is asked here: a version, an environment, a word.
const OUTPUT_MAX: u64 = 4 << 20;

/// Run a program and return what it wrote to stdout. It is killed when it has not ended in time.
pub fn output_within(command: Command, timeout: Duration) -> Result<(Ended, Vec<u8>), String> {
    output_until(command, timeout, &|| false)
}

/// The words a program wrote that `stop` ended: what `output_until` says then.
pub const STOPPED: &str = "it was stopped";

/// `output_within`, and ended at once, with `STOPPED`, when `stop` says so. It is asked every 50 ms.
pub fn output_until(command: Command, timeout: Duration, stop: &dyn Fn() -> bool) -> Result<(Ended, Vec<u8>), String> {
    output_until_io(command, timeout, stop).map_err(|e| e.to_string())
}

/// Keep timeouts distinct for callers that back off after a hung program.
pub(crate) fn output_until_io(mut command: Command, timeout: Duration, stop: &dyn Fn() -> bool) -> std::io::Result<(Ended, Vec<u8>)> {
    use std::io::{Error, ErrorKind};
    let what = command.get_program().to_string_lossy().into_owned();
    command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    let until = Instant::now() + timeout;
    let mut child = loop {
        match spawn(&mut command) {
            // A program that was just written. Another thread started a child while it was open, and that
            // child has the file too, until it becomes its own program.
            Err(e) if e.kind() == std::io::ErrorKind::ExecutableFileBusy && Instant::now() < until => {
                std::thread::sleep(Duration::from_millis(10));
            }
            other => break other.map_err(|e| Error::other(format!("cannot run {what}: {e}")))?,
        }
    };
    let mut stdout = child.stdout.take().expect("piped");
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut out = Vec::new();
        let _ = std::io::Read::read_to_end(&mut std::io::Read::take(&mut stdout, OUTPUT_MAX + 1), &mut out);
        // Closed here, so that one that still writes ends.
        drop(stdout);
        let _ = tx.send(out);
    });
    let mut looks = 0u32;
    let ended = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Ended::from(status),
            Ok(None) if Instant::now() >= until => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(Error::new(ErrorKind::TimedOut, format!("{what} did not answer within {} s", timeout.as_secs_f64())));
            }
            Ok(None) if looks.is_multiple_of(5) && stop() => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(Error::other(STOPPED));
            }
            Ok(None) => {
                looks = looks.wrapping_add(1);
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(Error::other(format!("{what}: {e}")));
            }
        }
    };
    // A program it left behind can hold the pipe open. What has ended is not waited for longer than this.
    let left = until.saturating_duration_since(Instant::now()).max(Duration::from_millis(200));
    let out = rx.recv_timeout(left).map_err(|_| Error::other(format!("{what} left its output open")))?;
    if out.len() as u64 > OUTPUT_MAX {
        return Err(Error::other(format!("{what} wrote too much")));
    }
    Ok((ended, out))
}

/// What can be known of a process that is not a child.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Seen {
    /// The one that is meant, and it runs.
    It,
    /// That one is gone. The number may be another's now.
    Gone,
    /// It could not be found out. That says nothing about the process.
    Unknown(String),
}

/// A process as it was when somebody looked.
struct Look {
    zombie: bool,
    start: String,
    /// Nobody but its user may read this one.
    program: Result<PathBuf, String>,
}

/// None when there is no process with this number.
#[cfg(target_os = "linux")]
fn look(pid: u32) -> Result<Option<Look>, String> {
    let gone = |e: &std::io::Error| e.kind() == std::io::ErrorKind::NotFound || e.raw_os_error() == Some(nix::libc::ESRCH);
    let data = match std::fs::read(format!("/proc/{pid}/stat")) {
        Ok(d) => d,
        Err(e) if gone(&e) && Path::new("/proc/self/stat").exists() => return Ok(None),
        Err(e) => return Err(format!("/proc/{pid}/stat: {e}")),
    };
    let fields = || {
        let name_end = data.iter().rposition(|b| *b == b')')?;
        let all = String::from_utf8_lossy(data.get(name_end + 2..)?).into_owned();
        let mut all = all.split_whitespace();
        Some((all.next()?.to_string(), all.nth(18)?.to_string()))
    };
    let (state, ticks) = fields().ok_or_else(|| format!("/proc/{pid}/stat cannot be read"))?;
    // The same count after a restart of the machine is another process, so without this it is no identity.
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").map_err(|e| format!("the id of this boot: {e}"))?;
    let start = format!("{}/{ticks}", boot.trim());
    if state == "Z" || state == "X" {
        return Ok(Some(Look { zombie: true, start, program: Err("it has ended".into()) }));
    }
    let path = match std::fs::read_link(format!("/proc/{pid}/exe")) {
        Ok(p) => p,
        Err(e) if gone(&e) => return Ok(None),
        Err(e) => return Ok(Some(Look { zombie: false, start, program: Err(format!("/proc/{pid}/exe: {e}")) })),
    };
    // The file may have been replaced or removed since.
    let text = path.to_string_lossy();
    let program = text.strip_suffix(" (deleted)").map(PathBuf::from).unwrap_or(path.clone());
    Ok(Some(Look { zombie: false, start, program: Ok(program) }))
}

/// Keep the normalized UTC start string recorded by earlier versions using ps -o lstart.
#[cfg(any(test, target_os = "macos"))]
fn mac_start(seconds: u64) -> Option<String> {
    let time = std::time::UNIX_EPOCH.checked_add(Duration::from_secs(seconds))?;
    let iso = crate::contract::rfc3339(time);
    let day = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"][(seconds / 86400 % 7) as usize];
    let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][iso[5..7].parse::<usize>().ok()? - 1];
    Some(format!("{day} {month} {} {} {}", iso[8..10].parse::<u8>().ok()?, &iso[11..19], &iso[..4]))
}

#[cfg(target_os = "macos")]
fn look(pid: u32) -> Result<Option<Look>, String> {
    use sysinfo::{Pid, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind};
    if pid == 0 || pid > i32::MAX as u32 {
        return Err("invalid pid".into());
    }
    let id = Pid::from_u32(pid);
    let mut system = System::new();
    system.refresh_processes_specifics(ProcessesToUpdate::Some(&[id]), true, ProcessRefreshKind::nothing().with_exe(UpdateKind::Always));
    let Some(process) = system.process(id) else {
        // Failure to inspect a live process is not proof of exit.
        return match nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid as i32), None) {
            Err(nix::errno::Errno::ESRCH) => Ok(None),
            _ => Err(format!("cannot inspect pid {pid}")),
        };
    };
    let seconds = process.start_time();
    if seconds == 0 {
        return Err(format!("unknown start time for pid {pid}"));
    }
    let start = mac_start(seconds).ok_or_else(|| format!("invalid start time for pid {pid}"))?;
    let program =
        process.exe().filter(|path| path.is_absolute()).map(Path::to_owned).ok_or_else(|| format!("unknown executable for pid {pid}"));
    Ok(Some(Look { zombie: process.status() == ProcessStatus::Zombie, start, program }))
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn look(pid: u32) -> Result<Option<Look>, String> {
    let mut c = Command::new("/bin/ps");
    c.args(["-o", "stat=", "-o", "lstart=", "-o", "comm=", "-p", &pid.to_string()]).env_clear().env("LC_ALL", "C").env("TZ", "UTC");
    let (ended, out) = output_within(c, Duration::from_secs(10))?;
    let text = String::from_utf8_lossy(&out).into_owned();
    match (ended.code, text.trim()) {
        (Some(0), line) if !line.is_empty() => read_ps(line).map(Some).ok_or_else(|| format!("ps said {line:?}")),
        // That is how it says that there is none.
        (Some(1), "") => Ok(None),
        _ => Err(format!("ps ended with {ended}")),
    }
}

/// `Ss   Tue Dec 16 02:17:33 2026 /a path/to/program`
#[cfg(any(not(any(target_os = "linux", target_os = "macos")), test))]
fn read_ps(line: &str) -> Option<Look> {
    let mut rest = line.trim();
    let mut word = || {
        let (w, r) = rest.split_once(char::is_whitespace)?;
        rest = r.trim_start();
        Some(w.to_string())
    };
    let state = word()?;
    let start = [word()?, word()?, word()?, word()?, word()?].join(" ");
    Some(Look { zombie: state.starts_with('Z'), start, program: Ok(rest.into()) })
}

/// When a process started, as the system says it. On Linux that is a count since boot, so the boot's own id
/// stands in front. None when there is none, or when it cannot be found out.
pub fn start_time(pid: u32) -> Option<String> {
    look(pid).ok().flatten().map(|l| l.start)
}

/// Whether it may still run. False only when that is known.
pub fn may_run(pid: u32, start: Option<&str>) -> bool {
    look(pid).map_or(true, |l| l.is_some_and(|l| !l.zombie && start.is_none_or(|s| s == l.start)))
}

/// The process exists and is more than an entry its parent has not collected.
pub fn alive(pid: u32) -> bool {
    look(pid).is_ok_and(|l| l.is_some_and(|l| !l.zombie))
}

/// The pid is still the process that was recorded: alive, started at that time, running that program.
/// `start` is None when it could not be found out then.
pub fn recorded(pid: u32, start: Option<&str>, program: &Path) -> Seen {
    judge(look(pid), start, program)
}

fn judge(look: Result<Option<Look>, String>, start: Option<&str>, program: &Path) -> Seen {
    let l = match look {
        Err(why) => return Seen::Unknown(why),
        Ok(None) => return Seen::Gone,
        Ok(Some(l)) if l.zombie => return Seen::Gone,
        Ok(Some(l)) => l,
    };
    match (start, l.program) {
        // Another start is another process, whatever it runs and whoever may know.
        (Some(s), _) if s != l.start => Seen::Gone,
        (None, _) => Seen::Unknown("when it started was not recorded".into()),
        (_, Ok(p)) if p == program => Seen::It,
        // The same process by its number and its start. Its file was moved, or it runs another program now.
        (_, Ok(p)) => Seen::Unknown(format!("its program is {} now", p.display())),
        (_, Err(why)) => Seen::Unknown(why),
    }
}

/// A process that an earlier supervisor started and that outlived it. It is nobody's child here, so its number
/// can be given to another process at any moment. On Linux this holds on to the process itself.
#[derive(Debug, Clone)]
pub struct Held {
    pid: u32,
    start: Option<String>,
    program: PathBuf,
    #[cfg(target_os = "linux")]
    handle: std::sync::Arc<Handle>,
}

#[cfg(target_os = "linux")]
#[derive(Debug, Default)]
struct Handle {
    fd: std::sync::OnceLock<std::os::fd::OwnedFd>,
    /// It is known to be of the process that is meant. That stays so, whatever can be read of it later.
    sure: std::sync::atomic::AtomicBool,
}

impl Held {
    pub fn new(pid: u32, start: Option<String>, program: PathBuf) -> Self {
        let me = Self {
            pid,
            start,
            program,
            #[cfg(target_os = "linux")]
            handle: Default::default(),
        };
        #[cfg(target_os = "linux")]
        me.seen();
        me
    }

    /// The handle, if there is one. An error in opening it may be gone by the next time (no file left to open),
    /// so it is tried again whenever it is asked for.
    #[cfg(target_os = "linux")]
    fn take_hold(&self) -> Option<&std::os::fd::OwnedFd> {
        if self.handle.fd.get().is_none()
            && let Ok(h) = open_handle(self.pid)
        {
            let _ = self.handle.fd.set(h);
        }
        self.handle.fd.get()
    }

    /// Whether it is held, or only known by its number, which is then looked at before each signal.
    pub fn has_handle(&self) -> bool {
        #[cfg(target_os = "linux")]
        return self.handle.fd.get().is_some();
        #[cfg(not(target_os = "linux"))]
        false
    }

    /// The handle comes first, then the look at who has the number, and then whether the handle's process still
    /// runs. A number is not given away while its process runs. So when all three say yes, the handle is of the
    /// process that was looked at, whichever of the looks before this one said nothing.
    pub fn seen(&self) -> Seen {
        #[cfg(test)]
        if self.program == Path::new(tests::REFUSES) {
            return Seen::It;
        }
        #[cfg(target_os = "linux")]
        if let Some(h) = self.take_hold() {
            use std::sync::atomic::Ordering::SeqCst;
            let sure = self.handle.sure.load(SeqCst);
            let looked = if sure { Seen::It } else { recorded(self.pid, self.start.as_deref(), &self.program) };
            use rustix::event::{PollFd, PollFlags, Timespec, poll};
            let mut one = [PollFd::new(h, PollFlags::IN)];
            return match poll(&mut one, Some(&Timespec { tv_sec: 0, tv_nsec: 0 })) {
                Ok(0) => {
                    self.handle.sure.fetch_or(looked == Seen::It, SeqCst);
                    looked
                }
                // Whichever process had the number when it was opened has ended, so the one that is meant has too.
                Ok(_) => Seen::Gone,
                Err(e) => Seen::Unknown(e.to_string()),
            };
        }
        recorded(self.pid, self.start.as_deref(), &self.program)
    }

    /// One that is there and may not be signalled. It stands for no process, and nothing is sent.
    #[cfg(test)]
    pub fn refused() -> Self {
        Self::new(u32::MAX, None, tests::REFUSES.into())
    }

    /// Whether it was sent. False when the process is gone.
    pub fn signal(&self, s: nix::sys::signal::Signal) -> Result<bool, String> {
        #[cfg(test)]
        if self.program == Path::new(tests::REFUSES) {
            return Err("not permitted".into());
        }
        match self.seen() {
            Seen::Gone => return Ok(false),
            Seen::Unknown(why) => return Err(why),
            Seen::It => {}
        }
        #[cfg(target_os = "linux")]
        if let Some(h) = self.handle.fd.get() {
            use rustix::process::{Signal, pidfd_send_signal};
            let s = Signal::from_named_raw(s as i32).ok_or("no such signal")?;
            return match pidfd_send_signal(h, s) {
                Ok(()) => Ok(true),
                Err(rustix::io::Errno::SRCH) => Ok(false),
                Err(e) => Err(e.to_string()),
            };
        }
        send(self.pid, s)
    }
}

#[cfg(target_os = "linux")]
fn open_handle(pid: u32) -> std::io::Result<std::os::fd::OwnedFd> {
    use rustix::process::{Pid, PidfdFlags, pidfd_open};
    #[cfg(test)]
    if tests::NO_HANDLES.get() {
        return Err(std::io::Error::other("this test has none"));
    }
    let pid = i32::try_from(pid).ok().and_then(Pid::from_raw).ok_or(std::io::ErrorKind::InvalidInput)?;
    Ok(pidfd_open(pid, PidfdFlags::empty())?)
}

/// Signal a number. Only for a child that nobody has collected, or right after it was looked at.
pub fn send(pid: u32, s: nix::sys::signal::Signal) -> Result<bool, String> {
    let pid = i32::try_from(pid).ok().filter(|n| *n > 0).ok_or("invalid process number")?;
    match nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), s) {
        Ok(()) => Ok(true),
        Err(nix::errno::Errno::ESRCH) => Ok(false),
        Err(e) => Err(e.to_string()),
    }
}

/// A program that a unit test starts: with a `PATH`, and with nothing of whoever runs the tests.
#[cfg(test)]
pub fn bare(program: &str) -> Command {
    let mut c = Command::new(program);
    c.env_clear().env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
    c
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub const REFUSES: &str = "/refuses/signals";

    #[test]
    fn a_process_is_known_by_more_than_its_pid() {
        let me = std::process::id();
        let exe = std::env::current_exe().unwrap().canonicalize().unwrap();
        let start = start_time(me).unwrap();
        assert_eq!(recorded(me, Some(&start), &exe), Seen::It);
        assert_eq!(recorded(me, Some("another time"), &exe), Seen::Gone);
        assert!(matches!(recorded(me, Some(&start), Path::new("/bin/another")), Seen::Unknown(_)));
        let mut child = spawn(&mut bare("true")).unwrap();
        let pid = child.id();
        std::thread::sleep(Duration::from_millis(200));
        assert!(!alive(pid), "a zombie is not alive");
        child.wait().unwrap();
        assert!(!alive(pid));
    }

    /// Nothing that fails while one looks is a sign that the process has ended.
    #[test]
    fn what_cannot_be_read_is_not_taken_for_gone() {
        let l = |zombie, start: &str, program: Result<&str, &str>| {
            Ok(Some(Look { zombie, start: start.into(), program: program.map(PathBuf::from).map_err(String::from) }))
        };
        let seen = |look| judge(look, Some("then"), Path::new("/a/runner"));
        let denied = || Seen::Unknown("denied".into());
        assert_eq!(seen(Err("denied".into())), denied());
        assert_eq!(seen(l(false, "then", Err("denied"))), denied());
        assert_eq!(seen(l(false, "then", Ok("/a/runner"))), Seen::It);
        // Its number is another user's process now, and what that runs is nobody's business.
        assert_eq!(seen(l(false, "later", Err("denied"))), Seen::Gone);
        assert_eq!(seen(l(false, "later", Ok("/a/runner"))), Seen::Gone, "the same program, started again");
        let moved = seen(l(false, "then", Ok("/a/runner.old")));
        assert!(matches!(&moved, Seen::Unknown(why) if why.contains("runner.old")), "{moved:?}");
        assert!(matches!(judge(l(false, "then", Ok("/a/runner")), None, Path::new("/a/runner")), Seen::Unknown(_)));
        assert_eq!(judge(Ok(None), None, Path::new("/a/runner")), Seen::Gone);
        assert_eq!(seen(l(true, "then", Ok("/a/runner"))), Seen::Gone);
        assert_eq!(seen(Ok(None)), Seen::Gone);
    }

    /// The number is given to another process between the look and the signal. Here it is, by force: the handle is
    /// of one process, and the number is of another.
    #[test]
    #[cfg(target_os = "linux")]
    fn a_signal_goes_to_the_process_and_not_to_its_number() {
        let start = || spawn(bare("sleep").arg("60")).unwrap();
        let (mut meant, mut other) = (start(), start());
        let exe = look(meant.id()).unwrap().unwrap().program.unwrap();
        let mut h = Held::new(meant.id(), start_time(meant.id()), exe);
        assert_eq!(h.seen(), Seen::It);
        h.pid = other.id();
        meant.kill().unwrap();
        // Not collected yet, and over all the same.
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(h.seen(), Seen::Gone);
        meant.wait().unwrap();
        assert_eq!((h.seen(), h.signal(nix::sys::signal::Signal::SIGKILL)), (Seen::Gone, Ok(false)));
        std::thread::sleep(Duration::from_millis(100));
        assert!(alive(other.id()));
        other.kill().unwrap();
        other.wait().unwrap();
    }

    /// What the system says that a process runs.
    pub fn program_of(pid: u32) -> PathBuf {
        look(pid).unwrap().unwrap().program.unwrap()
    }

    thread_local! {
        /// No handle can be opened on this thread, as with an old kernel or when no more files can be opened.
        pub static NO_HANDLES: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    }

    /// A program that a test may rename, and a process of it.
    #[cfg(target_os = "linux")]
    fn renamed_while_it_runs() -> (tempfile::TempDir, Child, Held, impl Fn(bool)) {
        let d = tempfile::tempdir().unwrap();
        let (file, away) = (d.path().join("runner"), d.path().join("elsewhere"));
        // The shell, which waits for a line that never comes, and ends with the test. Not a tool such as sleep:
        // where one file is every tool of the system, it asks at its start what its file is called, which is
        // "elsewhere" a moment later, and ends.
        std::fs::copy("/bin/sh", &file).unwrap();
        let child = spawn(bare(file.to_str().unwrap()).args(["-c", "read line"]).stdin(Stdio::piped())).unwrap();
        let (to, back) = (file.clone(), away.clone());
        let name = move |is_away: bool| if is_away { std::fs::rename(&to, &back) } else { std::fs::rename(&back, &to) }.unwrap();
        name(true);
        let h = Held::new(child.id(), start_time(child.id()), file);
        (d, child, h, name)
    }

    /// The first look says nothing, and a later one does. The handle that was there from the start is used then.
    #[test]
    #[cfg(target_os = "linux")]
    fn a_first_look_that_says_nothing_does_not_cost_the_handle() {
        let (_d, mut meant, mut h, away) = renamed_while_it_runs();
        assert!(matches!(h.seen(), Seen::Unknown(_)), "{:?}", h.seen());
        let kill = nix::sys::signal::Signal::SIGKILL;
        assert!(h.signal(kill).is_err() && h.has_handle(), "nothing is sent to what is not known");
        away(false);
        assert_eq!(h.seen(), Seen::It);
        // What is known once stays so.
        away(true);
        assert_eq!(h.seen(), Seen::It);
        // The number is somebody else's now, by force, and the signal goes to the process.
        let mut other = spawn(bare("sleep").arg("60")).unwrap();
        h.pid = other.id();
        assert_eq!(h.signal(kill), Ok(true));
        meant.wait().unwrap();
        assert_eq!(h.seen(), Seen::Gone);
        assert!(alive(other.id()));
        other.kill().unwrap();
        other.wait().unwrap();
    }

    /// Opening it fails, and does not any more: it is held from then on. Until then it can be said that it is not.
    #[test]
    #[cfg(target_os = "linux")]
    fn a_handle_that_could_not_be_opened_is_asked_for_again() {
        let mut child = spawn(bare("sleep").arg("60")).unwrap();
        let exe = look(child.id()).unwrap().unwrap().program.unwrap();
        NO_HANDLES.set(true);
        let h = Held::new(child.id(), start_time(child.id()), exe);
        assert_eq!((h.seen(), h.has_handle()), (Seen::It, false));
        NO_HANDLES.set(false);
        assert_eq!((h.seen(), h.has_handle()), (Seen::It, true));
        NO_HANDLES.set(true);
        assert_eq!(h.signal(nix::sys::signal::Signal::SIGKILL), Ok(true));
        child.wait().unwrap();
        assert_eq!(h.seen(), Seen::Gone);
        // Without one it is ended by its number, after a look.
        let mut child = spawn(bare("sleep").arg("60")).unwrap();
        let exe = look(child.id()).unwrap().unwrap().program.unwrap();
        let h = Held::new(child.id(), start_time(child.id()), exe);
        assert_eq!((h.signal(nix::sys::signal::Signal::SIGKILL), h.has_handle()), (Ok(true), false));
        child.wait().unwrap();
        NO_HANDLES.set(false);
    }

    #[test]
    fn the_words_of_ps_are_read() {
        let l = read_ps("Ss   Tue Dec 16 02:17:33 2026 /a path/to/runner\n").unwrap();
        assert_eq!((l.zombie, l.start.as_str(), l.program), (false, "Tue Dec 16 02:17:33 2026", Ok("/a path/to/runner".into())));
        assert!(read_ps("Z Tue Dec  1 02:17:33 2026 <defunct>").unwrap().zombie);
        assert!(read_ps("Ss Tue").is_none());
        assert_eq!(mac_start(0).as_deref(), Some("Thu Jan 1 00:00:00 1970"));
        assert_eq!(mac_start(1_797_371_429).as_deref(), Some("Tue Dec 15 21:50:29 2026"));
    }

    #[test]
    fn a_program_that_hangs_is_killed() {
        let d = tempfile::tempdir().unwrap();
        let mut c = bare("sh");
        c.args(["-c", "echo $$ > \"$0\"; exec sleep 30"]).arg(d.path().join("pid"));
        let t = Instant::now();
        assert!(output_within(c, Duration::from_millis(500)).unwrap_err().contains("did not answer"));
        assert!(t.elapsed() < Duration::from_secs(5));
        let pid = std::fs::read_to_string(d.path().join("pid")).unwrap().trim().parse().unwrap();
        assert!(!alive(pid), "it still runs");
    }

    #[test]
    fn a_program_that_writes_too_much_is_refused() {
        let t = Instant::now();
        let mut c = bare("head");
        c.args(["-c", "20000000", "/dev/zero"]);
        assert!(output_within(c, Duration::from_secs(60)).unwrap_err().contains("too much"));
        assert!(t.elapsed() < Duration::from_secs(20));
    }

    #[test]
    fn an_illegal_instruction_is_told_from_a_crash() {
        let run = |s: &str| {
            let mut c = bare("sh");
            c.args(["-c", s]);
            output_within(c, Duration::from_secs(10)).unwrap().0
        };
        assert!(run("kill -ILL $$").illegal_instruction());
        assert!(!run("kill -SEGV $$").illegal_instruction());
        assert_eq!(run("exit 3"), Ended { code: Some(3), signal: None });
    }
}
