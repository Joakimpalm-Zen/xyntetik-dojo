//! What a start needs from this machine: the folders, the login shell's environment, the Runner binary.
use crate::contract::{ApiError, Code};
use crate::limits::{MIN_RUNNER, SOCKET_PATH_MAX};
use crate::process::output_within;
use std::collections::BTreeMap;
use std::ffi::{OsStr, OsString};
use std::io::{self, Write};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

#[derive(Debug, Clone)]
pub struct Paths {
    /// `~/.dojo/runner-control`
    pub runner: PathBuf,
    /// `~/.dojo/run`, or what `DOJO_RUNNER_RUN_DIR` names.
    pub run: PathBuf,
}

impl Paths {
    pub fn from_env() -> Result<Self, String> {
        let home = std::env::var_os("HOME").filter(|h| !h.is_empty()).ok_or("HOME is not set")?;
        let dojo = Path::new(&home).join(".dojo");
        let run = std::env::var_os("DOJO_RUNNER_RUN_DIR").filter(|d| !d.is_empty()).map(PathBuf::from);
        Ok(Self { runner: dojo.join("runner-control"), run: run.unwrap_or_else(|| dojo.join("run")) })
    }
    pub fn socket(&self) -> PathBuf {
        self.run.join("runner.sock")
    }
    pub fn lock(&self) -> PathBuf {
        self.run.join("supervisor.lock")
    }
    /// Beside the records. Whoever has it is the only one that reads or writes them. Not the name of the other one:
    /// somebody may keep both in one folder.
    pub fn records_lock(&self) -> PathBuf {
        self.runner.join("records.lock")
    }
    pub fn profiles(&self) -> PathBuf {
        self.runner.join("profiles")
    }
    pub fn versions(&self) -> PathBuf {
        self.runner.join("versions")
    }
    /// Which version a start uses, when the user chose one.
    pub fn selected(&self) -> PathBuf {
        self.runner.join("selected")
    }
    /// The newest release, as it was last asked for.
    pub fn latest(&self) -> PathBuf {
        self.runner.join("latest.json")
    }
    pub fn logs(&self) -> PathBuf {
        self.runner.join("logs")
    }
    pub fn managed(&self) -> PathBuf {
        self.runner.join("managed.json")
    }
    /// The folder of the user's own Runner files, beside this one: `~/.dojo/runner`. The local override lies there.
    pub fn local_folder(&self) -> PathBuf {
        self.runner.with_file_name("runner")
    }
    /// The first bytes that a fit before a download fetches, in one folder for each question.
    pub fn fit(&self) -> PathBuf {
        self.runner.join("fit")
    }

    /// Make the folders, the socket's for this user alone.
    pub fn prepare(&self) -> Result<(), String> {
        let socket = self.socket();
        if socket.as_os_str().len() > SOCKET_PATH_MAX {
            return Err(format!(
                "the socket's path is longer than {SOCKET_PATH_MAX} bytes: {}. Set DOJO_RUNNER_RUN_DIR to a shorter folder",
                socket.display()
            ));
        }
        for dir in [&self.run, &self.runner, &self.logs()] {
            let say = |e: io::Error| format!("{}: {e}", dir.display());
            std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).map_err(say)?;
            let meta = dir.symlink_metadata().map_err(say)?;
            if !meta.is_dir() {
                return Err(format!("{} must be a directory, not a link", dir.display()));
            }
            if meta.uid() != nix::unistd::geteuid().as_raw() {
                return Err(format!("{} belongs to another user", dir.display()));
            }
        }
        let run = self.run.display();
        let mode = std::fs::metadata(&self.run).map_err(|e| format!("{run}: {e}"))?.mode();
        if mode & 0o077 == 0 {
            return Ok(());
        }
        // Dojo's own folder is put right. One that somebody named may have another use, and is left as it is.
        if self.runner.parent().is_none_or(|dojo| dojo.join("run") != self.run) {
            return Err(format!(
                "{run} is open to other users. Name a folder of its own with DOJO_RUNNER_RUN_DIR, or close it: chmod 700 {run}"
            ));
        }
        std::fs::set_permissions(&self.run, std::fs::Permissions::from_mode(0o700)).map_err(|e| format!("{run}: {e}"))
    }
}

/// What a file of Dojo's own is opened for by its name: only to be read, or to be written or added to, and then
/// made for this user alone where there is none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Open {
    Look,
    Write,
    Append,
    Log,
}

/// Open a file that Dojo keeps under a fixed name, and that it writes in place. Under that name there may be
/// something that is not Dojo's: a link, a second name of another file, a folder, a pipe. What is written would
/// go into whatever that leads to, and whoever reads would read another file, or wait at a pipe for good. So a
/// link is not followed, a pipe holds nobody up, and only a file with this one name is taken. All of it before a
/// byte is changed, and `Open::Look` makes and changes nothing.
pub fn open_own(p: &Path, how: Open) -> io::Result<std::fs::File> {
    let not_ours = || {
        let why = "is a link or no ordinary file, and not from Dojo, so it is left as it is. Move it and try again";
        io::Error::other(format!("{} {why}", p.display()))
    };
    let mut o = std::fs::File::options();
    o.custom_flags(nix::libc::O_NOFOLLOW | nix::libc::O_NONBLOCK);
    match how {
        Open::Look => o.read(true),
        Open::Write => o.read(true).write(true).create(true).truncate(false).mode(0o600),
        Open::Log | Open::Append => o.read(true).append(true).create(true).mode(0o600),
    };
    let mut f = o.open(p).map_err(|e| {
        // What the system says of a link differs from one to the next. What lies there says it.
        if p.symlink_metadata().is_ok_and(|m| !m.is_file()) {
            not_ours()
        } else {
            io::Error::new(e.kind(), format!("{}: {e}", p.display()))
        }
    })?;
    let m = f.metadata()?;
    if !m.is_file() || m.nlink() != 1 || m.uid() != nix::unistd::geteuid().as_raw() {
        return Err(not_ours());
    }
    // Several failed launches may append diagnostics before any supervisor can clear them.
    // Only trim the validated file descriptor, never reopen the name.
    if how == Open::Append && m.len() >= crate::limits::SAID_MAX && f.try_lock().is_ok() {
        use std::io::{Read, Seek, SeekFrom};
        // Keep the last half for diagnostics from the preceding failure.
        let keep = crate::limits::SAID_MAX / 2;
        let mut tail = Vec::new();
        f.seek(SeekFrom::Start(f.metadata()?.len().saturating_sub(keep)))?;
        (&mut f).take(keep).read_to_end(&mut tail)?;
        f.set_len(0)?;
        f.write_all(&tail)?;
        f.unlock()?;
    }
    Ok(f)
}

/// Bound local control records as well as messages received over the socket.
pub fn read_own(path: &Path) -> io::Result<Vec<u8>> {
    use std::io::Read;
    let mut bytes = vec![];
    open_own(path, Open::Look)?.take(crate::limits::BODY_MAX as u64 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > crate::limits::BODY_MAX {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "control record is too large"));
    }
    Ok(bytes)
}

pub fn selected(paths: &Paths) -> String {
    read_own(&paths.selected()).ok().and_then(|b| String::from_utf8(b).ok()).unwrap_or_default()
}

/// The end of a file of Dojo's own as text, `most` bytes of it. Empty when there is no such file.
pub fn end_of_own(p: &Path, most: u64) -> String {
    use std::io::{Read, Seek, SeekFrom};
    let mut text = vec![];
    if let Ok(mut f) = open_own(p, Open::Look) {
        let from = f.metadata().map_or(0, |m| m.len().saturating_sub(most));
        let _ = f.seek(SeekFrom::Start(from)).and_then(|_| f.take(most).read_to_end(&mut text));
    }
    String::from_utf8_lossy(&text).into_owned()
}

/// Write a file whole or not at all, for this user alone.
///
/// A `.part` that an earlier one left is cleared away. A link there is somebody's: it stays, what it leads to is
/// not touched, and nothing is written.
pub fn write_private(path: &Path, text: &str) -> io::Result<()> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    // Retire only old-format staging files. Concurrent writers each own a different file.
    let old = path.with_extension("part");
    if is_own_file(&old)?
        && let Err(e) = std::fs::remove_file(old)
        && e.kind() != io::ErrorKind::NotFound
    {
        return Err(e);
    }
    let (part, mut f) = loop {
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let part = path.with_extension(format!("{}-{n}.part", std::process::id()));
        match std::fs::File::options().write(true).create_new(true).mode(0o600).open(&part) {
            Ok(f) => break (part, f),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    };
    let written = f.write_all(text.as_bytes()).and_then(|_| f.sync_all()).and_then(|_| std::fs::rename(&part, path));
    if written.is_err() {
        let _ = std::fs::remove_file(part);
    }
    written
}

/// Whether there is a file of this name. An error for a link and for anything else that Dojo does not make there.
pub fn is_own_file(path: &Path) -> io::Result<bool> {
    match path.symlink_metadata() {
        Ok(m) if m.is_file() => Ok(true),
        Ok(_) => {
            let why = "is in the way and not from Dojo, so it is left as it is. Move it and try again";
            Err(io::Error::other(format!("{} {why}", path.display())))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

/// What a Runner is given of the environment (3.5). Everything else stays behind.
fn passed_on(name: &str) -> bool {
    ["HOME", "USER", "PATH", "LANG", "TMPDIR", "LD_LIBRARY_PATH", "CUDA_VISIBLE_DEVICES", "HF_TOKEN", "RUNNER_HF_CACHE", "XDG_RUNTIME_DIR"]
        .contains(&name)
        // Runner fetches models with curl, and the supervisor fetches Runner.
        || ["https_proxy", "http_proxy", "all_proxy", "no_proxy"].contains(&&*name.to_ascii_lowercase())
        || name.starts_with("LC_")
}

pub type Env = BTreeMap<OsString, OsString>;

const MARK: &[u8] = b"\0dojo-runner environment\0";

/// What `dojo-runner env-dump` prints: a mark, then the names and values that are passed on. Run inside the
/// login shell. A shell's greeting stands before the mark and is skipped.
pub fn dump_env() -> Vec<u8> {
    let mut out = MARK.to_vec();
    for (k, v) in std::env::vars_os().filter(|(k, _)| k.to_str().is_some_and(passed_on)) {
        out.extend_from_slice(k.as_bytes());
        out.push(b'=');
        out.extend_from_slice(v.as_bytes());
        out.push(0);
    }
    out
}

fn read_dump(out: &[u8]) -> Option<Env> {
    let at = out.windows(MARK.len()).position(|w| w == MARK)? + MARK.len();
    let mut env = Env::new();
    for pair in out[at..].split(|b| *b == 0) {
        let Some(eq) = pair.iter().position(|b| *b == b'=') else { continue };
        if !str::from_utf8(&pair[..eq]).is_ok_and(passed_on) {
            continue;
        }
        env.insert(OsString::from_vec(pair[..eq].to_vec()), OsString::from_vec(pair[eq + 1..].to_vec()));
    }
    Some(env)
}

/// The environment for a Runner, from the user's login shell. The shell is interactive as well, as it is for
/// a pane in Dojo today: many set their PATH and tokens in the file only an interactive shell reads. When it
/// gives nothing, the supervisor's own (`around`) is used, and the second value says why.
pub fn shell_env(program: &Path, around: &Env, timeout: Duration) -> (Env, Option<String>) {
    let shell = around
        .get(OsStr::new("SHELL"))
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(|| nix::unistd::User::from_uid(nix::unistd::geteuid()).ok().flatten().map(|u| u.shell));
    let asked = (|| {
        let shell = shell.ok_or("no login shell is known")?;
        let quoted = program.to_str().filter(|p| !p.contains(['\'', '\\'])).ok_or("this program's path cannot be quoted")?;
        let mut c = Command::new(&shell);
        c.env_clear().envs(around).args(["-l", "-i", "-c", &format!("'{quoted}' env-dump")]);
        let (_, out) = output_within(c, timeout)?;
        read_dump(&out).ok_or_else(|| format!("{} printed no environment", shell.display()))
    })();
    let (mut env, why) = match asked {
        Ok(env) => (env, None),
        Err(why) => {
            let kept = around.iter().filter(|(k, _)| k.to_str().is_some_and(passed_on));
            (kept.map(|(k, v)| (k.clone(), v.clone())).collect(), Some(why))
        }
    };
    // Runner keeps its claims on GPU memory there. Two with different folders do not see each other's.
    let dir = format!("/run/user/{}", nix::unistd::geteuid());
    if std::fs::metadata(&dir).is_ok_and(|m| m.is_dir() && m.uid() == nix::unistd::geteuid().as_raw()) {
        env.insert("XDG_RUNTIME_DIR".into(), dir.into());
    }
    (env, why)
}

pub fn parse_version(s: &str) -> Option<(u32, u32, u32)> {
    let mut parts = s.trim().split('.').map(|p| p.parse().ok());
    let v = (parts.next()??, parts.next()??, parts.next()??);
    parts.next().is_none().then_some(v)
}

/// What a start without any Runner says, and what to do about it.
pub const NONE_INSTALLED: &str = "no Runner is installed. Install one in the Runner tab under Manage, then Versions, \
     or from a terminal with dojo runner version list and dojo runner version install VERSION";

/// The Runner that a start uses: what `~/.dojo/runner-control/selected` names (a version, or "path"), else the
/// newest under `versions/`, else `runner` on the login shell's PATH.
pub fn select_binary(paths: &Paths, path: Option<&OsStr>) -> Result<PathBuf, ApiError> {
    let on_path = || {
        std::env::split_paths(path?)
            .map(|d| d.join("runner"))
            .find(|c| c.is_absolute() && std::fs::metadata(c).is_ok_and(|m| m.is_file() && m.mode() & 0o111 != 0))
    };
    let installed = crate::releases::installed(paths);
    let none = |why: String| ApiError::new(Code::NoBinary, why);
    let selected = selected(paths);
    let found = match selected.trim() {
        "" => {
            let newest = installed.last().map(|(_, p)| p.clone());
            newest.or_else(on_path).ok_or_else(|| none(NONE_INSTALLED.into()))?
        }
        "path" => on_path().ok_or_else(|| none("no runner on the PATH".into()))?,
        v if parse_version(v).is_some() => {
            let one = installed.iter().find(|(had, _)| had == v).map(|(_, p)| p.clone());
            one.ok_or_else(|| none(format!("Runner {v} is selected and not installed")))?
        }
        other => return Err(none(format!("the selected version {other:?} is no version"))),
    };
    found.canonicalize().map_err(|e| none(format!("{}: {e}", found.display())))
}

/// Ask a Runner its version, in the environment it will be started in, and refuse one that is too old for this
/// program or for the profile.
pub fn check_version(binary: &Path, min: Option<&str>, env: &Env, timeout: Duration) -> Result<String, ApiError> {
    let mut c = Command::new(binary);
    c.arg("--version").env_clear().envs(env);
    let (ended, out) = output_within(c, timeout).map_err(|e| ApiError::new(Code::NoBinary, e))?;
    if ended.illegal_instruction() {
        return Err(ApiError::new(Code::CpuUnsupported, "Runner stopped on an instruction this processor does not have"));
    }
    // What it printed counts only when it ended as it should.
    let text = if ended.code == Some(0) { String::from_utf8_lossy(&out) } else { Default::default() };
    let raw_version = text.trim().strip_prefix("runner ").unwrap_or("");
    let version = raw_version.strip_suffix(" (t3)").unwrap_or(raw_version).to_string();
    let Some(have) = parse_version(&version) else {
        return Err(ApiError::new(Code::NoBinary, format!("{} is not a Runner: it ended with {ended}", binary.display())));
    };
    let mut need = MIN_RUNNER;
    if let Some(min) = min {
        let min = parse_version(min)
            .ok_or_else(|| ApiError::new(Code::ProfileInvalid, "min_runner: is no version").with("field", "min_runner"))?;
        need = need.max(min);
    }
    if have < need {
        let (a, b, c) = need;
        return Err(ApiError::new(Code::BinaryTooOld, format!("Runner {version} is too old, {a}.{b}.{c} or later is needed"))
            .with("runner_version", version));
    }
    Ok(version)
}

/// The file systems that other machines can have mounted too, by the number that Linux gives each (`statfs`). A
/// lock on one of them may hold on this machine only. One that a program of its own serves (sshfs) says only that
/// it is such a one, so it is not known here.
#[cfg(any(target_os = "linux", test))]
fn network_type(number: u64) -> Option<&'static str> {
    Some(match number & 0xFFFF_FFFF {
        0x6969 => "nfs",
        0x517B | 0xFF53_4D42 | 0xFE53_4D42 => "smb",
        0x5346_414F | 0x6B41_4653 => "afs",
        0x00C3_6400 => "ceph",
        0x0BD0_0BD0 => "lustre",
        0x0102_1997 => "9p",
        0x4750_4653 => "gpfs",
        0x1983_0326 => "beegfs",
        0x0116_1970 => "gfs2",
        0x7461_636F => "ocfs2",
        _ => return None,
    })
}

/// The same by the name that macOS gives each.
#[cfg(any(not(target_os = "linux"), test))]
fn network_name(name: &str) -> Option<&'static str> {
    ["nfs", "smbfs", "afpfs", "webdav", "cifs"].into_iter().find(|n| *n == name)
}

/// The kind of network file system this folder is on, if it is on one.
pub fn network_home(folder: &Path) -> Option<&'static str> {
    let s = nix::sys::statfs::statfs(folder).ok()?;
    #[cfg(target_os = "linux")]
    return network_type(s.filesystem_type().0 as u64);
    #[cfg(not(target_os = "linux"))]
    return network_name(s.filesystem_type_name());
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_network_file_system_is_known_by_its_type() {
        // As the kernel gives them, which can be a signed number.
        for (number, kind) in [(0x6969_i64, "nfs"), (0xFF53_4D42_u32 as i32 as i64, "smb"), (0xFE53_4D42, "smb"), (0x0BD0_0BD0, "lustre")] {
            assert_eq!(network_type(number as u64), Some(kind));
        }
        // ext4, xfs, btrfs, tmpfs, overlay, zfs, fuse
        for number in [0xEF53_u64, 0x5846_5342, 0x9123_683E, 0x0102_1994, 0x794C_7630, 0x2FC1_2FC1, 0x6573_5546] {
            assert_eq!(network_type(number), None, "{number:x}");
        }
        assert_eq!((network_name("smbfs"), network_name("apfs")), (Some("smbfs"), None));
        let d = tempfile::tempdir().unwrap();
        assert_eq!((network_home(d.path()), network_home(Path::new("/none"))), (None, None));
    }

    use super::*;

    #[test]
    fn a_greeting_before_the_environment_is_skipped() {
        let mut out = b"Welcome!\nPATH=/wrong\n".to_vec();
        out.extend_from_slice(MARK);
        out.extend_from_slice(b"PATH=/a:/b\0LC_ALL=C\0LANG=\0SECRET=x\0LD_PRELOAD=/x.so\0");
        let env = read_dump(&out).unwrap();
        assert_eq!(env[OsStr::new("PATH")], "/a:/b");
        // A shell can print after the mark as well, and the mark is no secret.
        assert_eq!(env.keys().collect::<Vec<_>>(), ["LANG", "LC_ALL", "PATH"]);
        assert!(read_dump(b"PATH=/a").is_none());
    }

    #[test]
    fn a_program_that_fails_after_its_version_is_no_runner() {
        let d = tempfile::tempdir().unwrap();
        let f = d.path().join("runner");
        let asks = |end: &str| {
            std::fs::write(&f, format!("#!/bin/sh\necho runner 1.25.1\n{end}\n")).unwrap();
            std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o755)).unwrap();
            let env = Env::from([("PATH".into(), "/usr/bin:/bin".into())]);
            check_version(&f, None, &env, Duration::from_secs(10))
        };
        assert_eq!(asks("exit 0").unwrap(), "1.25.1");
        std::fs::write(&f, "#!/bin/sh\necho 'runner 1.25.2 (t3)'\nexit 0\n").unwrap();
        let env = Env::from([("PATH".into(), "/usr/bin:/bin".into())]);
        assert_eq!(check_version(&f, None, &env, Duration::from_secs(10)).unwrap(), "1.25.2");
        std::fs::write(&f, "#!/bin/sh\necho 'runner 1.24.0'\nexit 0\n").unwrap();
        let old = check_version(&f, None, &env, Duration::from_secs(10)).unwrap_err();
        assert_eq!((old.code, &old.details["runner_version"]), (Code::BinaryTooOld, &serde_json::json!("1.24.0")));
        for end in ["exit 1", "kill -SEGV $$"] {
            assert_eq!(asks(end).unwrap_err().code, Code::NoBinary, "{end}");
        }
    }

    #[test]
    fn only_the_listed_names_are_passed_on() {
        assert!(["HF_TOKEN", "LC_TIME", "PATH", "https_proxy", "NO_PROXY"].iter().all(|n| passed_on(n)));
        assert!(["SSH_AUTH_SOCK", "RUNNER_GPU_FALLBACK", "DOJO_PANE", "LD_PRELOAD"].iter().all(|n| !passed_on(n)));
    }

    #[test]
    fn the_newest_version_is_chosen_by_number_unless_one_is_selected() {
        let d = tempfile::tempdir().unwrap();
        let paths = Paths { runner: d.path().into(), run: d.path().join("run") };
        assert_eq!(select_binary(&paths, None).unwrap_err().code, Code::NoBinary);
        for v in ["1.9.0", "1.25.0", "1.25.1.part"] {
            std::fs::create_dir_all(paths.versions().join(v)).unwrap();
            std::fs::write(paths.versions().join(v).join("runner"), "").unwrap();
        }
        assert!(select_binary(&paths, None).unwrap().ends_with("1.25.0/runner"));
        std::fs::write(d.path().join("selected"), "1.9.0\n").unwrap();
        assert!(select_binary(&paths, None).unwrap().ends_with("1.9.0/runner"));
        std::fs::write(d.path().join("selected"), "../x").unwrap();
        assert_eq!(select_binary(&paths, None).unwrap_err().code, Code::NoBinary);
    }

    #[test]
    fn controller_state_rejects_directory_links_before_writing() {
        for component in ["run", "control", "control/logs"] {
            let home = tempfile::tempdir().unwrap();
            let other = tempfile::tempdir().unwrap();
            std::fs::set_permissions(other.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
            let paths = Paths { runner: home.path().join("control"), run: home.path().join("run") };
            std::fs::create_dir_all(home.path().join(component).parent().unwrap()).unwrap();
            std::os::unix::fs::symlink(other.path(), home.path().join(component)).unwrap();
            assert!(paths.prepare().is_err(), "accepted link at {component}");
            assert_eq!(other.path().metadata().unwrap().mode() & 0o777, 0o755);
            assert!(other.path().read_dir().unwrap().next().is_none());
        }
    }

    #[test]
    fn controller_state_bounds_repeated_startup_errors() {
        let home = tempfile::tempdir().unwrap();
        let log = home.path().join("supervisor.err");
        let half = crate::limits::SAID_MAX as usize / 2;
        let old = "x".repeat(half);
        let recent = "y".repeat(half);
        std::fs::write(&log, format!("{old}{recent}")).unwrap();
        let mut f = open_own(&log, Open::Append).unwrap();
        f.write_all(b"new failure").unwrap();
        assert_eq!(f.metadata().unwrap().len(), crate::limits::SAID_MAX / 2 + 11);
        assert_eq!(end_of_own(&log, crate::limits::SAID_MAX), format!("{recent}new failure"));
    }

    #[test]
    fn concurrent_private_writes_do_not_share_staging_files() {
        let d = tempfile::tempdir().unwrap();
        let f = d.path().join("latest.json");
        std::thread::scope(|scope| {
            for i in 0..12 {
                let f = &f;
                scope.spawn(move || write_private(f, &i.to_string().repeat(4096)).unwrap());
            }
        });
        let value = std::fs::read_to_string(&f).unwrap();
        assert!((0..12).any(|i| value == i.to_string().repeat(4096)));
        assert_eq!(std::fs::read_dir(d.path()).unwrap().count(), 1);
    }

    #[test]
    fn a_private_file_is_private_and_replaced_whole() {
        let d = tempfile::tempdir().unwrap();
        let f = d.path().join("managed.json");
        write_private(&f, "one").unwrap();
        write_private(&f, "two").unwrap();
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "two");
        assert_eq!(std::fs::metadata(&f).unwrap().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_dir(d.path()).unwrap().count(), 1);
        // What an earlier one left is no hindrance.
        let part = f.with_extension("part");
        std::fs::write(&part, "half").unwrap();
        write_private(&f, "three").unwrap();
        assert_eq!((std::fs::read_to_string(&f).unwrap().as_str(), part.exists()), ("three", false));
        // A link is, whether something is there or not, and what it leads to stays.
        let theirs = d.path().join("theirs");
        for there in [false, true] {
            if there {
                std::fs::write(&theirs, "theirs").unwrap();
            }
            std::os::unix::fs::symlink(&theirs, &part).unwrap();
            let e = write_private(&f, "four").unwrap_err().to_string();
            assert!(e.contains("left as it is") && e.contains(".part"), "{e}");
            assert_eq!((theirs.exists(), std::fs::read_link(&part).unwrap()), (there, theirs.clone()));
            std::fs::remove_file(&part).unwrap();
        }
        assert_eq!(std::fs::read_to_string(&theirs).unwrap(), "theirs");
        assert_eq!(std::fs::read_to_string(&f).unwrap(), "three");
    }
}
