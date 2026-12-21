//! Where a Runner comes from: its public releases.
//!
//! A file is installed when its SHA-256 is the one that the release's own `SHA256SUMS` names. Runner is
//! released more often than Dojo, so any version can be installed. Where `releases.json` in this program
//! names a digest for the version too, the two have to agree.
//!
//! `SHA256SUMS` comes from the same place as the file. It shows a damaged download, and not a release that
//! was replaced. Only a signature would (gap G23). So what was checked is kept beside the binary and shown.
use crate::contract::{ApiError, Check, Code, now};
use crate::limits::{ASSET_MAX, Limits, MIN_RUNNER, SUMS_MAX};
use crate::process;
use crate::setup::{Env, Paths, check_version, is_own_file, parse_version, write_private};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{RecvTimeoutError, sync_channel};
use std::time::Duration;

const SHIPPED: &str = include_str!("../releases.json");
const SUMS: &str = "SHA256SUMS";

/// The releases this program installs from.
#[derive(Debug, Clone, Deserialize)]
pub struct Source {
    #[serde(default = "github")]
    pub base: String,
    /// `owner/name`
    pub repository: String,
    /// For each version, the SHA-256 of each file.
    pub digests: BTreeMap<String, BTreeMap<String, String>>,
}

fn github() -> String {
    "https://github.com".into()
}

#[derive(Serialize)]
pub struct Offer {
    pub version: String,
    pub size_bytes: u64,
}

impl Source {
    /// Only quote a size from the bundled list for the exact bytes we will check.
    pub fn offers(&self, file: &str) -> Vec<Offer> {
        #[derive(Deserialize)]
        struct List {
            #[serde(default)]
            sizes: BTreeMap<String, BTreeMap<String, u64>>,
        }
        let shipped = Source::shipped();
        let list: List = serde_json::from_str(SHIPPED).expect("checked release sizes");
        let mut offers: Vec<_> = list
            .sizes
            .into_iter()
            .filter_map(|(version, sizes)| {
                let digest = shipped.digest(&version, file)?;
                let size_bytes = *sizes.get(file)?;
                (self.digest(&version, file) == Some(digest)).then_some(Offer { version, size_bytes })
            })
            .collect();
        offers.sort_by_key(|o| std::cmp::Reverse(parse_version(&o.version)));
        offers
    }

    pub fn shipped() -> Self {
        serde_json::from_str(SHIPPED).expect("releases.json is checked by a test")
    }
    pub fn digest(&self, version: &str, asset: &str) -> Option<&str> {
        self.digests.get(version)?.get(asset).map(String::as_str)
    }
    /// The page a person can read.
    pub fn page(&self, version: &str) -> String {
        format!("{}/{}/releases/tag/v{version}", self.base, self.repository)
    }
    fn file(&self, version: &str, name: &str) -> String {
        format!("{}/{}/releases/download/v{version}/{name}", self.base, self.repository)
    }
}

/// The file a release has for this machine.
pub fn asset() -> Option<&'static str> {
    if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
        Some("runner-linux-x86_64")
    } else if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        Some("runner-macos-arm64")
    } else {
        None
    }
}

fn failed(url: &str, why: impl std::fmt::Display) -> ApiError {
    ApiError::new(Code::DownloadFailed, format!("{url}: {why}")).retryable().with("url", url)
}

/// The proxy that the user's shell names, and not the one this process happened to be started with.
pub(crate) fn proxy(env: &Env) -> Option<ureq::Proxy> {
    let read = |names: &[&str]| names.iter().find_map(|n| env.get(OsStr::new(n))?.to_str().filter(|v| !v.is_empty()));
    let named = read(&["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"])?;
    let p = ureq::Proxy::new(named).ok()?;
    let mut b = ureq::Proxy::builder(p.protocol()).host(p.host()).port(p.port());
    if let Some(u) = p.username() {
        b = b.username(u);
    }
    if let Some(w) = p.password() {
        b = b.password(w);
    }
    for host in read(&["no_proxy", "NO_PROXY"]).unwrap_or("").split(',').map(str::trim).filter(|h| !h.is_empty()) {
        b = b.no_proxy(host);
    }
    b.build().ok()
}

fn agent(source: &Source, env: &Env, stall: Duration, redirects: u32) -> ureq::Agent {
    ureq::Agent::config_builder()
        .https_only(source.base.starts_with("https://"))
        // The machine's own certificates, as curl uses them: a company's proxy may have one of its own there.
        .tls_config(ureq::tls::TlsConfig::builder().root_certs(ureq::tls::RootCerts::PlatformVerifier).build())
        .proxy(proxy(env))
        .max_redirects(redirects)
        .max_redirects_will_error(redirects > 0)
        .timeout_resolve(Some(stall))
        .timeout_connect(Some(stall))
        .timeout_recv_response(Some(stall))
        .timeout_per_read(Some(stall))
        .user_agent("dojo-runner")
        .build()
        .into()
}

/// Takes a piece, with the size of the whole if that is known.
type Sink<'a> = dyn FnMut(&[u8], Option<u64>) -> Result<(), ApiError> + 'a;

enum Part {
    Total(Option<u64>),
    Bytes(Vec<u8>),
    End,
    Failed(ApiError),
}

/// Read a file of at most `most` bytes and give it to `sink` as it comes, with its size if that is known.
///
/// The connection has a thread of its own. Finding a name, connecting and a server that says nothing can each
/// take as long as `stall`, and a cancel must not wait for them.
fn fetch(agent: ureq::Agent, url: &str, most: u64, cancel: &dyn Fn() -> bool, sink: &mut Sink) -> Result<(), ApiError> {
    let (tx, rx) = sync_channel(8);
    let at = url.to_string();
    std::thread::spawn(move || {
        let response = match agent.get(&at).call() {
            Ok(r) => r,
            Err(ureq::Error::StatusCode(404)) => {
                let _ = tx.send(Part::Failed(ApiError::new(Code::NotFound, format!("{at} does not exist")).with("url", at)));
                return;
            }
            Err(e) => {
                let _ = tx.send(Part::Failed(failed(&at, e)));
                return;
            }
        };
        let total = response.headers().get("content-length").and_then(|v| v.to_str().ok()).and_then(|v| v.parse().ok());
        if tx.send(Part::Total(total)).is_err() {
            return;
        }
        let mut body = response.into_body().into_reader();
        let mut buf = vec![0; 64 << 10];
        loop {
            let part = match body.read(&mut buf) {
                Ok(0) => Part::End,
                Ok(n) => Part::Bytes(buf[..n].to_vec()),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => Part::Failed(failed(&at, e)),
            };
            let last = !matches!(part, Part::Bytes(_));
            // Nobody listens any more after a cancel.
            if tx.send(part).is_err() || last {
                return;
            }
        }
    });
    let (mut total, mut have) = (None, 0);
    let too_large = || failed(url, format!("it is larger than {most} bytes"));
    loop {
        if cancel() {
            return Err(ApiError::new(Code::Cancelled, "the download was cancelled"));
        }
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(Part::Total(t)) if t.is_some_and(|t: u64| t > most) => return Err(too_large()),
            Ok(Part::Total(t)) => total = t,
            Ok(Part::Bytes(b)) => {
                have += b.len() as u64;
                if have > most {
                    return Err(too_large());
                }
                sink(&b, total)?;
            }
            Ok(Part::End) if total.is_some_and(|t| t != have) => return Err(failed(url, "the connection ended too early")),
            Ok(Part::End) => return Ok(()),
            Ok(Part::Failed(e)) => return Err(e),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return Err(ApiError::new(Code::Internal, "the download's thread ended")),
        }
    }
}

/// `SHA256SUMS`: the name of each file and its digest. A `*` before a name says that it was read as binary.
fn read_sums(text: &str) -> impl Iterator<Item = (&str, String)> {
    text.lines().filter_map(|l| {
        let (digest, name) = l.trim_end().split_once(' ')?;
        let name = name.trim_start_matches(' ');
        let whole = digest.len() == 64 && digest.bytes().all(|b| b.is_ascii_hexdigit());
        whole.then(|| (name.strip_prefix('*').unwrap_or(name), digest.to_ascii_lowercase()))
    })
}

/// The digest for `asset`. Two different ones for it are none: nothing says which of them is meant.
fn sum_of(text: &str, asset: &str) -> Result<String, &'static str> {
    let mut all = read_sums(text).filter(|(name, _)| *name == asset).map(|(_, digest)| digest);
    let first = all.next().ok_or("does not name")?;
    if all.all(|d| d == first) { Ok(first) } else { Err("has two different digests for") }
}

fn hex(d: &[u8]) -> String {
    d.iter().map(|b| format!("{b:02x}")).collect()
}

fn digest_of(path: &Path) -> io::Result<String> {
    let mut h = Sha256::new();
    io::copy(&mut std::fs::File::open(path)?, &mut h)?;
    Ok(hex(&h.finalize()))
}

const RECORD: &str = "installed.json";
const RECORD_MAX: u64 = 64 << 10;

/// `installed.json`, beside a binary that Dojo installed.
#[derive(Debug, Serialize, Deserialize)]
struct Record {
    version: String,
    sha256: String,
    checks: Vec<Check>,
    installed_at: String,
    /// The file's size, number and times then. While they are the same, its digest need not be made again.
    #[serde(default)]
    file: String,
}

fn looks(binary: &Path) -> io::Result<String> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::metadata(binary)?;
    Ok(format!("{} {} {} {}.{} {}.{}", m.len(), m.dev(), m.ino(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec()))
}

fn record(folder: &Path, version: &str, sha256: &str, checks: &[Check]) -> io::Result<()> {
    let file = looks(&folder.join("runner"))?;
    let r = Record { version: version.into(), sha256: sha256.into(), checks: checks.into(), installed_at: now(), file };
    let place = folder.join(RECORD);
    is_own_file(&place)?;
    write_private(&place, &serde_json::to_string_pretty(&r)?)
}

/// The record in `folder`, when it is a file there. One that a link leads to says nothing about this folder, and
/// opening something that is no file could take for ever.
fn recorded(folder: &Path) -> Option<Record> {
    use nix::fcntl::OFlag;
    let only = (OFlag::O_NOFOLLOW | OFlag::O_NONBLOCK).bits();
    let f = std::fs::File::options().read(true).custom_flags(only).open(folder.join(RECORD)).ok()?;
    f.metadata().ok().filter(|m| m.is_file())?;
    let mut text = String::new();
    f.take(RECORD_MAX).read_to_string(&mut text).ok()?;
    serde_json::from_str(&text).ok()
}

/// The folder of this version, when that is one which Dojo made. Anybody can put a record beside a program, so
/// only a folder that lies in Dojo's own counts, and not a link there that leads elsewhere.
fn its_folder(paths: &Paths, binary: &Path) -> Option<PathBuf> {
    let (real, all) = (binary.canonicalize().ok()?, paths.versions().canonicalize().ok()?);
    let folder = real.parent()?;
    let named = folder.file_name() == binary.parent()?.file_name() && real.file_name() == binary.file_name();
    (folder.parent()? == all && named).then(|| folder.to_path_buf())
}

/// Make the folder for a download. What an earlier one left under that name is cleared away. It makes folders, so
/// a file or a link there is somebody's, and stays.
fn make_staging(staging: &Path) -> io::Result<()> {
    match staging.symlink_metadata() {
        Ok(m) if m.is_dir() => std::fs::remove_dir_all(staging)?,
        Ok(_) => return Err(io::Error::other("is in the way and not from Dojo, so it is left as it is. Move it and install again")),
        Err(_) => {}
    }
    let new = |recursive: bool, p: &Path| std::fs::DirBuilder::new().recursive(recursive).mode(0o700).create(p);
    staging.parent().map_or(Ok(()), |all| new(true, all))?;
    new(false, staging)
}

/// What these bytes had to pass when they were installed. Nothing for a file that Dojo did not install, and for
/// one that was changed since. It can take as long as reading the file.
pub fn checks_of(paths: &Paths, binary: &Path) -> Vec<Check> {
    let Some(folder) = its_folder(paths, binary) else { return vec![] };
    let Some(r) = recorded(&folder).filter(|r| folder.file_name().is_some_and(|f| *f == *r.version)) else { return vec![] };
    let same = looks(binary).is_ok_and(|l| l == r.file) || digest_of(binary).is_ok_and(|d| d == r.sha256);
    if same { r.checks } else { vec![] }
}

/// What can be refused before anything is fetched: the version's name, its age, the machine.
pub fn check(version: &str) -> Result<(), ApiError> {
    let parsed = parse_version(version).filter(|(a, b, c)| format!("{a}.{b}.{c}") == version);
    let Some(parsed) = parsed else {
        return Err(ApiError::new(Code::InvalidRequest, format!("{version:?} is no version, which looks like 1.25.1")));
    };
    if parsed < MIN_RUNNER {
        let (a, b, c) = MIN_RUNNER;
        return Err(ApiError::new(Code::BinaryTooOld, format!("Runner {version} is too old, {a}.{b}.{c} or later is needed")));
    }
    if asset().is_none() {
        let what = format!("Runner has no release for {} on {}", std::env::consts::OS, std::env::consts::ARCH);
        return Err(ApiError::new(Code::HostUnsupported, what));
    }
    Ok(())
}

/// The digest that the release's own `SHA256SUMS` names for one of its files.
fn published(
    source: &Source,
    env: &Env,
    limits: &Limits,
    version: &str,
    asset: &str,
    cancel: &dyn Fn() -> bool,
) -> Result<String, ApiError> {
    let mut sums = Vec::new();
    let url = source.file(version, SUMS);
    fetch(agent(source, env, limits.download_stall, 10), &url, SUMS_MAX, cancel, &mut |b, _| {
        sums.extend_from_slice(b);
        Ok(())
    })?;
    let text = String::from_utf8_lossy(&sums);
    sum_of(&text, asset)
        .map_err(|why| ApiError::new(Code::NotInChecksums, format!("{SUMS} of {} {version} {why} {asset}", source.repository)))
}

/// Fetch one file of a release into a new file `to`, and refuse it when it has not this digest.
fn fetch_file(
    source: &Source,
    env: &Env,
    limits: &Limits,
    (version, asset, digest): (&str, &str, &str),
    to: &Path,
    cancel: &dyn Fn() -> bool,
    progress: &dyn Fn(u64, Option<u64>),
) -> Result<(), ApiError> {
    let io = |e: io::Error| ApiError::internal(&to.to_string_lossy(), e);
    let mut f = std::fs::File::options().write(true).create_new(true).mode(0o600).open(to).map_err(io)?;
    let (mut h, mut have) = (Sha256::new(), 0);
    let url = source.file(version, asset);
    fetch(agent(source, env, limits.download_stall, 10), &url, ASSET_MAX, cancel, &mut |b, total| {
        f.write_all(b).map_err(io)?;
        h.update(b);
        have += b.len() as u64;
        progress(have, total);
        Ok(())
    })?;
    f.sync_all().map_err(io)?;
    let got = hex(&h.finalize());
    if got != digest {
        let why = format!("{asset} of {} {version} is not what {SUMS} says. Nothing was installed", source.repository);
        return Err(ApiError::new(Code::ChecksumMismatch, why).retryable().with("expected", digest).with("actual", got));
    }
    Ok(())
}

/// Install a version that `check` let through, beside the others and whole or not at all.
pub fn install(
    source: &Source,
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    version: &str,
    cancel: &dyn Fn() -> bool,
    progress: &dyn Fn(u64, Option<u64>),
) -> Result<(), ApiError> {
    let asset = asset().unwrap_or_default();
    process::cpu_runs_runner()?;
    let pinned = source.digest(version, asset);
    let place = paths.versions().join(version);
    let there = place.join("runner");
    // One that is there is never written over. It is the published file, or it is refused.
    let same = |digest: &str, checks: &[Check]| {
        let io = |e| ApiError::internal(&there.to_string_lossy(), e);
        if digest_of(&there).map_err(io)? != digest {
            let why = format!("{} is there already, and is not the published file. It is left as it is", there.display());
            return Err(ApiError::new(Code::ChecksumMismatch, why));
        }
        // The right file, and in a place of somebody else's. It was read for this answer. Nothing is written there.
        if its_folder(paths, &there).is_none() {
            return Ok(());
        }
        let mut all = checks_of(paths, &there);
        all.extend(checks);
        all.sort();
        all.dedup();
        record(&place, version, digest, &all).map_err(io)
    };
    // With a digest of our own, that needs no network.
    if let (Some(pin), true) = (pinned, there.exists()) {
        return same(pin, &[Check::BuiltInDigest]);
    }

    let published = published(source, env, limits, version, asset, cancel)?;
    if let Some(pin) = pinned
        && pin != published
    {
        let why = format!("the release of Runner {version} was changed after this Dojo was built. Nothing was installed");
        return Err(ApiError::new(Code::ChecksumMismatch, why).with("expected", pin).with("actual", published));
    }
    if there.exists() {
        return same(&published, &[Check::ReleaseSums]);
    }

    let staging = paths.versions().join(format!(".{version}.part"));
    let io = |e: io::Error| ApiError::internal(&staging.to_string_lossy(), e);
    make_staging(&staging).map_err(io)?;
    let result = (|| {
        let file = staging.join("runner");
        fetch_file(source, env, limits, (version, asset, &published), &file, cancel, progress)?;
        // Only now may it run, and it has to say what it is.
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).map_err(io)?;
        let says = check_version(&file, None, env, limits.version_timeout)?;
        if says != version {
            let why = format!("the file of Runner {version} says that it is {says}. Nothing was installed");
            return Err(ApiError::new(Code::ChecksumMismatch, why));
        }
        if cancel() {
            return Err(ApiError::new(Code::Cancelled, "the download was cancelled"));
        }
        let checks: &[_] = if pinned.is_some() { &[Check::ReleaseSums, Check::BuiltInDigest] } else { &[Check::ReleaseSums] };
        record(&staging, version, &published, checks).map_err(io)?;
        std::fs::rename(&staging, &place).map_err(io)
    })();
    if result.is_err() {
        let _ = std::fs::remove_dir_all(&staging);
    }
    result
}

/// What a supervisor that ended in the middle of a download left behind. The caller is the only one at work.
pub fn clean(paths: &Paths) {
    for e in std::fs::read_dir(paths.versions()).into_iter().flatten().flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        // It makes a folder. A file or a link with that name is somebody's.
        let part = name.strip_prefix('.').and_then(|n| n.strip_suffix(".part"));
        if e.file_type().is_ok_and(|t| t.is_dir()) && (name == EARLIER_STAGING || part.is_some_and(|v| parse_version(v).is_some())) {
            let _ = std::fs::remove_dir_all(e.path());
        }
    }
}

/// The versions installed beside each other, the oldest first.
pub fn installed(paths: &Paths) -> Vec<(String, PathBuf)> {
    let mut all: Vec<_> = std::fs::read_dir(paths.versions())
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| Some((e.file_name().into_string().ok()?, e.path().join("runner"))))
        .filter(|(v, p)| parse_version(v).is_some() && p.is_file())
        .collect();
    all.sort_by_key(|(v, _)| parse_version(v));
    all
}

/// Where Dojo's earlier Runner pane kept the Runner it fetched: `~/.dojo/runner/runner`.
pub fn earlier_place(paths: &Paths) -> PathBuf {
    paths.local_folder().join("runner")
}

/// What the earlier Runner is, as a start with nothing installed or chosen would take it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Earlier {
    #[serde(serialize_with = "show_path")]
    pub path: PathBuf,
    /// The release whose built-in digest its bytes have.
    pub version: Option<String>,
    /// Such a start copies it in and uses the copy.
    pub usable: bool,
    pub reason: Option<String>,
}

fn show_path<S: serde::Serializer>(path: &Path, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&path.to_string_lossy())
}

const EARLIER_STAGING: &str = ".earlier.part";

/// What the earlier file and its folder look like without reading either: to know when the file has to be read
/// again. The folder's own entry counts as well, never one that a link leads to: a link put in the folder's place,
/// even to the same folder, reads again.
pub fn earlier_stamp(paths: &Paths) -> Option<String> {
    use std::os::unix::fs::MetadataExt;
    let at = earlier_place(paths);
    let one = |m: std::fs::Metadata| {
        let (mt, mtn, ct, ctn) = (m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec());
        format!("{:o} {} {} {} {} {mt}.{mtn} {ct}.{ctn}", m.mode(), m.uid(), m.dev(), m.ino(), m.len())
    };
    let folder = at.parent()?.symlink_metadata().ok()?;
    // The file is looked at only in a folder that is one: through a link it would be another's.
    let file = if folder.is_dir() { at.symlink_metadata().map(one).unwrap_or_default() } else { String::new() };
    Some(format!("{} / {file}", one(folder)))
}

/// The earlier file, opened to be read: a file of this user's under that very name, in a folder of this user's
/// under its own name, never one that a link leads to. The folder is often open to the user's group. That is why
/// only the bytes read here count, and only a copy of them is ever run.
fn open_earlier(at: &Path) -> Result<Option<std::fs::File>, String> {
    use nix::errno::Errno;
    use nix::fcntl::{OFlag, openat};
    use std::os::unix::fs::MetadataExt;
    let me = nix::unistd::geteuid().as_raw();
    let (Some(dir), Some(name)) = (at.parent(), at.file_name()) else { return Ok(None) };
    let link = |p: &Path| p.symlink_metadata().is_ok_and(|m| m.file_type().is_symlink());
    let only = (OFlag::O_NOFOLLOW | OFlag::O_DIRECTORY).bits();
    let folder = match std::fs::File::options().read(true).custom_flags(only).open(dir) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(_) if link(dir) => return Err(format!("{} is a link, which is not followed", dir.display())),
        Err(e) => return Err(format!("{}: {e}", dir.display())),
    };
    if folder.metadata().map_err(|e| format!("{}: {e}", dir.display()))?.uid() != me {
        return Err(format!("{} belongs to another user", dir.display()));
    }
    let how = OFlag::O_RDONLY | OFlag::O_NOFOLLOW | OFlag::O_NONBLOCK | OFlag::O_CLOEXEC;
    let f = match openat(&folder, name, how, nix::sys::stat::Mode::empty()) {
        Ok(fd) => std::fs::File::from(fd),
        Err(Errno::ENOENT) => return Ok(None),
        Err(_) if link(at) => return Err(format!("{} is a link, which is not followed", at.display())),
        Err(e) => return Err(format!("{}: {e}", at.display())),
    };
    let m = f.metadata().map_err(|e| format!("{}: {e}", at.display()))?;
    if !m.is_file() {
        return Err(format!("{} is no regular file", at.display()));
    }
    if m.uid() != me {
        return Err(format!("{} belongs to another user", at.display()));
    }
    if m.len() > ASSET_MAX {
        return Err(format!("{} is larger than any Runner release", at.display()));
    }
    Ok(Some(f))
}

/// The newest release whose built-in digest for this machine's file is `digest`.
fn pinned_version(source: &Source, digest: &str) -> Option<String> {
    let asset = asset()?;
    let known = source.digests.iter().filter(|(_, files)| files.get(asset).is_some_and(|d| d.eq_ignore_ascii_case(digest)));
    known.map(|(v, _)| v.clone()).max_by_key(|v| parse_version(v))
}

fn unknown_earlier(at: &Path) -> String {
    format!("{} is no Runner release whose digest this Dojo has built in, so it is not run", at.display())
}

/// The earlier Runner as it is now, read and hashed and never run or copied. None when there is no such file.
pub fn look_earlier(source: &Source, paths: &Paths) -> Option<Earlier> {
    let path = earlier_place(paths);
    let said = |version: Option<String>, why: String| Earlier { path: path.clone(), version, usable: false, reason: Some(why) };
    let mut f = match open_earlier(&path) {
        Ok(None) => return None,
        Ok(Some(f)) => f,
        Err(why) => return Some(said(None, why)),
    };
    let mut h = Sha256::new();
    if let Err(e) = io::copy(&mut (&mut f).take(ASSET_MAX), &mut h) {
        return Some(said(None, format!("{}: {e}", path.display())));
    }
    let Some(version) = pinned_version(source, &hex(&h.finalize())) else { return Some(said(None, unknown_earlier(&path))) };
    match check(&version) {
        Ok(()) => Some(Earlier { path, version: Some(version), usable: true, reason: None }),
        Err(e) => Some(said(Some(version), e.message)),
    }
}

/// Copy the earlier Runner into `versions/`, when its bytes are a release whose digest this program has built in.
/// The bytes that are hashed are the ones written into a folder of this user's alone, so a file that changes while
/// it is read is no risk, and the copy has to say that it is that version before it is kept. The file itself is
/// never run, written or moved. `Ok(None)`: there is no such file. The caller holds the lock for this, and has
/// found no version chosen or installed and none on the PATH.
pub fn adopt_earlier(source: &Source, paths: &Paths, env: &Env, limits: &Limits) -> Result<Option<String>, String> {
    let at = earlier_place(paths);
    let Some(mut from) = open_earlier(&at)? else { return Ok(None) };
    if asset().is_none() {
        return Err(format!("Runner has no release for {} on {}", std::env::consts::OS, std::env::consts::ARCH));
    }
    let staging = paths.versions().join(EARLIER_STAGING);
    let io = |e: io::Error| format!("{}: {e}", staging.display());
    make_staging(&staging).map_err(io)?;
    let result = (|| {
        let file = staging.join("runner");
        let mut to = std::fs::File::options().write(true).create_new(true).mode(0o600).open(&file).map_err(io)?;
        let mut h = Sha256::new();
        let mut buf = vec![0; 64 << 10];
        let mut have = 0;
        loop {
            let n = match from.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(format!("{}: {e}", at.display())),
            };
            have += n as u64;
            if have > ASSET_MAX {
                return Err(format!("{} is larger than any Runner release", at.display()));
            }
            h.update(&buf[..n]);
            to.write_all(&buf[..n]).map_err(io)?;
        }
        to.sync_all().map_err(io)?;
        drop(to);
        let digest = hex(&h.finalize());
        let version = pinned_version(source, &digest).ok_or_else(|| unknown_earlier(&at))?;
        check(&version).map_err(|e| e.message)?;
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o700)).map_err(io)?;
        let says = check_version(&file, None, env, limits.version_timeout).map_err(|e| e.message)?;
        if says != version {
            return Err(format!("{} says that it is Runner {says}, and has the digest of {version}, so it is not used", at.display()));
        }
        record(&staging, &version, &digest, &[Check::BuiltInDigest]).map_err(io)?;
        let place = paths.versions().join(&version);
        match std::fs::rename(&staging, &place) {
            Ok(()) => Ok(Some(version)),
            // An install of the same version came first, and keeps its place.
            Err(_) if place.join("runner").is_file() => Ok(Some(version)),
            Err(e) => Err(format!("{}: {e}", place.display())),
        }
    })();
    if staging.symlink_metadata().is_ok() {
        let _ = std::fs::remove_dir_all(&staging);
    }
    result
}

/// The newest release. The address that names it answers with where that is, and needs no account or quota.
pub fn latest(source: &Source, env: &Env, stall: Duration) -> Result<String, ApiError> {
    let url = format!("{}/{}/releases/latest", source.base, source.repository);
    let r = agent(source, env, stall, 0).head(&url).call().map_err(|e| failed(&url, e))?;
    let to = r.headers().get("location").and_then(|v| v.to_str().ok()).unwrap_or("");
    to.rsplit_once("/releases/tag/v")
        .map(|(_, v)| v.to_string())
        .filter(|v| parse_version(v).is_some())
        .ok_or_else(|| failed(&url, "it names no release"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_folder_that_a_download_left_is_cleared_up() {
        let d = tempfile::tempdir().unwrap();
        let paths = Paths { runner: d.path().join("runner"), run: d.path().join("run") };
        let at = |n: &str| paths.versions().join(n);
        for folder in [".1.25.1.part", ".mine.part", "1.25.1.part"] {
            std::fs::create_dir_all(at(folder)).unwrap();
        }
        std::fs::write(at(".1.25.2.part"), "a stranger's").unwrap();
        std::os::unix::fs::symlink(at(".mine.part"), at(".1.25.3.part")).unwrap();
        clean(&paths);
        let there = |n: &str| at(n).symlink_metadata().is_ok();
        assert!(!there(".1.25.1.part"));
        for n in [".mine.part", "1.25.1.part", ".1.25.2.part", ".1.25.3.part"] {
            assert!(there(n), "{n}");
        }
    }

    #[test]
    fn the_shipped_list_is_whole() {
        let s = Source::shipped();
        assert_eq!(s.base, "https://github.com");
        for file in ["runner-macos-arm64", "runner-linux-x86_64"] {
            let offers = s.offers(file);
            assert_eq!(offers.len(), s.digests.len());
            assert!(offers.iter().any(|o| o.version == "1.26.0"));
            assert!(offers.iter().all(|o| (1..=ASSET_MAX).contains(&o.size_bytes)));
            assert!(offers.windows(2).all(|p| parse_version(&p[0].version) > parse_version(&p[1].version)));
        }
        assert!(s.offers("unknown").is_empty());
        let (a, b, c) = MIN_RUNNER;
        assert!(s.digests.contains_key(&format!("{a}.{b}.{c}")), "the oldest that works can be installed");
        for (v, files) in &s.digests {
            assert!(parse_version(v).is_some());
            for name in ["runner-linux-x86_64", "runner-macos-arm64"] {
                let d = &files[name];
                assert!(d.len() == 64 && d.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')), "{v} {name}");
            }
        }
    }

    #[test]
    fn a_checksum_file_is_read_in_both_forms() {
        let (a, b) = ("A".repeat(64), "b".repeat(64));
        let text = format!("{a}  one\n{b} *two.exe\r\nshort  three\n\n{}  four\n", "g".repeat(64));
        let s = read_sums(&text);
        assert_eq!(s.collect::<Vec<_>>(), [("one", "a".repeat(64)), ("two.exe", b)]);
    }

    #[test]
    fn what_cannot_be_installed_is_refused_first() {
        let code = |v| check(v).unwrap_err().code;
        for v in ["", "latest", "1.25", "1.25.1.0", "../1.25.1", "01.25.1", "1.25.1-rc1", "1.25.1 "] {
            assert_eq!(code(v), Code::InvalidRequest, "{v:?}");
        }
        assert_eq!(code("1.24.9"), Code::BinaryTooOld);
        if asset().is_some() {
            assert!(check("1.25.1").is_ok());
            assert!(check("1.99.0").is_ok(), "Runner is released more often than Dojo");
        }
    }

    #[test]
    fn the_proxy_is_the_shells() {
        let env = |pairs: &[(&str, &str)]| pairs.iter().map(|(k, v)| (k.into(), v.into())).collect::<Env>();
        assert!(proxy(&env(&[("http_proxy", "http://a:1")])).is_none(), "releases come over https");
        let p = proxy(&env(&[
            ("ALL_PROXY", "http://a:1"),
            ("https_proxy", &format!("http://{}@b:2", "me:word")),
            ("NO_PROXY", "x.org, github.com"),
        ]))
        .unwrap();
        assert_eq!((p.host(), p.port(), p.username(), p.password()), ("b", 2, Some("me"), Some("word")));
        assert!(p.is_no_proxy(&"https://github.com/x".parse().unwrap()));
        assert!(!p.is_no_proxy(&"https://example.org/x".parse().unwrap()));
    }
}
