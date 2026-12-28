//! A model into Runner's cache by `runner --pull REPO:TAG --json`, held to the
//! revision and the parts of the fit that was accepted.
//!
//! Runner's `--pull` takes no revision: it lists the Hub and fetches what the repository has at that moment. So
//! the pull is held to the accepted fit twice. Before Runner runs, the Hub must still be at that revision, and
//! the name must mean the same parts. After it, every part must be among what Runner reports exactly once, and
//! nothing else may be, each with the Hub's digest wherever the Hub has one. Size never stands for a digest. A
//! part without one is told apart from others of its size by nothing: then the Hub is asked again after the pull
//! and must not have moved, and the result says `size_only`, never that the bytes were checked.
//!
//! Runner's own output on stderr is not shown and not kept: it can carry an address with a signature, or a
//! token. What goes wrong is said in this program's words.
use crate::contract::{ApiError, Code};
use crate::hub::{self, Hub, Listed, Missing, Spec, Stop};
use crate::limits::{BODY_MAX, Limits};
use crate::process::{self, Ended};
use crate::setup::Env;
use nix::sys::signal::{Signal, killpg};
use nix::unistd::Pid;
use serde_json::{Value, json};
use std::io::Read;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::Receiver;
use std::time::{Duration, Instant};

/// Far above Runner's answer for any model: a path, a size, and four fields for each part.
const ANSWER_MAX: u64 = 1 << 20;

/// What a pull is held to: the name, the revision the accepted fit read, and the parts it means there, with
/// the size and the digest the Hub gives for each.
#[derive(Debug, Clone)]
pub struct Pinned {
    pub spec: Spec,
    pub revision: String,
    pub parts: Vec<Listed>,
}

fn cancelled() -> ApiError {
    ApiError::new(Code::Cancelled, "it was cancelled")
}

fn short(revision: &str) -> &str {
    &revision[..revision.len().min(12)]
}

/// Something that is missing at the Hub, as an operation's error.
fn missing(m: Missing) -> ApiError {
    let code = if matches!(m.code, "not_found" | "missing_part") { Code::ModelNotFound } else { Code::DownloadFailed };
    let e = ApiError::new(code, m.message).with("missing", m.code);
    if m.code == "no_network" { e.retryable() } else { e }
}

fn stopped(s: Stop) -> ApiError {
    match s {
        Stop::Cancelled => cancelled(),
        Stop::Failed(e) => e,
        Stop::Missing(m) => missing(m),
    }
}

/// The repository is not what the accepted fit read. `fetched` says whether Runner has fetched anything for this
/// pull yet: a shell tells "nothing happened" from "bytes are in Runner's cache that are not the accepted ones".
fn changed_model(why: String, fetched: bool) -> ApiError {
    ApiError::new(Code::ModelChanged, why).with("fetched", fetched)
}

fn moved(accepted: &str, now: &str, when: &str, fetched: bool) -> ApiError {
    let why = format!(
        "the repository is at revision {} {when}, and the fit that was accepted read {}. Ask the fit again",
        short(now),
        short(accepted)
    );
    changed_model(why, fetched).with("accepted_revision", accepted).with("hub_revision", now)
}

/// Before Runner runs: the Hub as it is now, held against what the accepted fit read.
pub fn pin(
    hub: &Hub,
    env: &Env,
    limits: &Limits,
    spec: &Spec,
    revision: &str,
    files: Option<&[String]>,
    cancel: &dyn Fn() -> bool,
) -> Result<Pinned, ApiError> {
    let listing = hub::list(hub, env, limits.download_stall, BODY_MAX, &spec.repo, cancel).map_err(stopped)?;
    if listing.revision != revision {
        return Err(moved(revision, &listing.revision, "now", false));
    }
    let names = hub::select(&listing.names(), spec.tag.as_deref()).map_err(missing)?;
    if let Some(accepted) = files
        && accepted != names.as_slice()
    {
        let why = format!("{} means other files at revision {} than the fit that was accepted read", spec.target(), short(revision));
        return Err(changed_model(why, false).with("accepted_files", accepted.to_vec()).with("hub_files", names));
    }
    if names.iter().any(|n| hub::local_name(n).is_none()) {
        return Err(ApiError::new(Code::ModelNotFound, "a file of this model has a name that is not kept here"));
    }
    let parts = names.iter().filter_map(|n| listing.get(n).cloned()).collect();
    Ok(Pinned { spec: spec.clone(), revision: revision.into(), parts })
}

/// After a pull of a part that has no digest at the Hub: the Hub must still be where it was.
pub fn still_there(hub: &Hub, env: &Env, limits: &Limits, pinned: &Pinned, cancel: &dyn Fn() -> bool) -> Result<(), ApiError> {
    let listing = hub::list(hub, env, limits.download_stall, BODY_MAX, &pinned.spec.repo, cancel).map_err(stopped)?;
    if listing.revision != pinned.revision {
        let e = moved(&pinned.revision, &listing.revision, "after the pull", true);
        let why = format!("{}. A part without a digest at the Hub cannot be told from another of its size", e.message);
        return Err(ApiError { message: why, ..e });
    }
    Ok(())
}

/// The sum of the Hub's sizes of the parts. None when one is not known, or when the sum is larger than a
/// number holds: the sizes come from the Hub, and are not trusted to be sane.
pub fn listed_total(parts: &[Listed]) -> Option<u64> {
    parts.iter().try_fold(0u64, |total, p| total.checked_add(p.size?))
}

fn on_its_way(file: &Path) -> PathBuf {
    let mut name = file.as_os_str().to_owned();
    name.push(".part");
    name.into()
}

/// What Runner's cache holds of one part: its bytes, finished or on their way, and whether it is whole. A
/// `.part` with the Hub's size is whole too: Runner checks its digest before it renames it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Held {
    bytes: u64,
    whole: bool,
}

/// What the cache under `root` holds of each part, in the order of the parts: a finished part by its size, one
/// on its way by its `.part`. `root` is where the user keeps the cache, and may be a link. Below it nothing is
/// followed through a link: not the repository's folder, not a folder in it, not a file. No part counts for more
/// than the Hub's size of it. None when a folder on the way to a part is there but is no real folder: then a part
/// that grows looks like no part at all.
fn held(root: &Path, spec: &Spec, parts: &[Listed]) -> Option<Vec<Held>> {
    let there = |p: &Path| p.symlink_metadata().is_ok();
    let real_dir = |p: &Path| p.symlink_metadata().is_ok_and(|m| m.is_dir());
    let size = |p: &Path| p.symlink_metadata().ok().filter(|m| m.is_file()).map(|m| m.len());
    let dir = root.join(spec.repo.replace('/', "--"));
    if !real_dir(&dir) {
        return (!there(&dir)).then(|| vec![Held::default(); parts.len()]);
    }
    parts
        .iter()
        .map(|p| {
            let mut at = dir.clone();
            let mut steps: Vec<&str> = p.name.split('/').collect();
            let leaf = steps.pop().unwrap_or_default();
            for step in steps {
                at.push(step);
                if !real_dir(&at) {
                    return (!there(&at)).then_some(Held::default());
                }
            }
            let file = at.join(leaf);
            if let Some(coming) = size(&on_its_way(&file)) {
                return Some(Held { bytes: p.size.map_or(coming, |s| coming.min(s)), whole: p.size == Some(coming) });
            }
            let whole = size(&file).filter(|n| p.size.is_none_or(|s| *n == s));
            Some(Held { bytes: whole.unwrap_or(0), whole: whole.is_some() })
        })
        .collect()
}

/// How much of the parts is in Runner's cache under `root`, by the rules of `held`; nothing when it cannot be seen.
pub fn done_bytes(root: &Path, spec: &Spec, parts: &[Listed]) -> u64 {
    held(root, spec, parts).map_or(0, |all| all.iter().fold(0, |sum, h| sum.saturating_add(h.bytes)))
}

/// Whether Runner's pull has been quiet for longer than it may be. Any change in what the cache holds is a sign
/// of life, a smaller count too: Runner removes a `.part` left by an earlier pull before it fetches that part
/// again. Runner checks the digest of a whole part before it renames it, and of a part already in the cache
/// before it keeps it, and writes nothing meanwhile. So while the cache holds a whole part and no part on its
/// way has grown in this pull, the quiet may be such a check, and the longer limit applies.
struct Quiet {
    seen: Option<Vec<Held>>,
    grew: Vec<bool>,
    since: Instant,
}

impl Quiet {
    fn new(now: Instant) -> Self {
        Quiet { seen: None, grew: vec![], since: now }
    }

    fn look(&mut self, now: Instant, held: Vec<Held>) {
        match &self.seen {
            Some(before) if *before == held => return,
            Some(before) => {
                for ((grew, was), is) in self.grew.iter_mut().zip(before).zip(&held) {
                    *grew |= !is.whole && is.bytes > was.bytes;
                }
            }
            None => self.grew = vec![false; held.len()],
        }
        self.seen = Some(held);
        self.since = now;
    }

    fn limit(&self, limits: &Limits) -> Duration {
        let held = self.seen.as_deref().unwrap_or_default();
        let fetching = held.iter().zip(&self.grew).any(|(h, grew)| *grew && !h.whole);
        if !fetching && held.iter().any(|h| h.whole) { limits.inventory_digest_timeout } else { limits.download_stall }
    }

    fn stalled(&self, now: Instant, limits: &Limits) -> bool {
        now.saturating_duration_since(self.since) >= self.limit(limits)
    }
}

/// End Runner and what it started (its `curl`): the whole group. SIGTERM first; the grace ends when every
/// program of the group has let go of Runner's output (`closed` answers), or after the stop limit. Then SIGKILL
/// to the group, and to Runner itself. Runner is collected only after that last signal: until then the number it
/// leaves, which is the group's, cannot be another's. Nothing here needs more than POSIX.
fn end(child: &mut Child, group: Pid, limits: &Limits, closed: &Receiver<Vec<u8>>) {
    let _ = killpg(group, Signal::SIGTERM);
    let _ = closed.recv_timeout(limits.stop_kill_after);
    let _ = killpg(group, Signal::SIGKILL);
    // Runner itself, should the group not be there: a wait that nobody ends would hold the operation for good.
    let _ = child.kill();
    let _ = child.wait();
}

/// Run `runner --pull REPO:TAG --json` in a process group of its own, with the user's environment, until it
/// ends or `cancel` says so. `progress` is told what is in the cache. Returns what it printed on stdout.
pub fn run(
    binary: &Path,
    env: &Env,
    limits: &Limits,
    pinned: &Pinned,
    root: Option<&Path>,
    cancel: &dyn Fn() -> bool,
    progress: &dyn Fn(u64),
) -> Result<Vec<u8>, ApiError> {
    let target = pinned.spec.target();
    let mut cmd = Command::new(binary);
    cmd.args(["--pull", &target, "--json"])
        .env_clear()
        .envs(env)
        .current_dir("/")
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if cancel() {
        return Err(cancelled());
    }
    let mut child = process::spawn(&mut cmd).map_err(|e| ApiError::new(Code::Internal, format!("Runner could not be started: {e}")))?;
    let group = Pid::from_raw(child.id() as i32);
    let (mut out, mut said) = (child.stdout.take().expect("piped"), child.stderr.take().expect("piped"));
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut answer = vec![];
        let _ = (&mut out).take(ANSWER_MAX + 1).read_to_end(&mut answer);
        let _ = tx.send(answer);
    });
    // Read, so that Runner never waits on a full pipe, and let go of.
    std::thread::spawn(move || drop(std::io::copy(&mut said, &mut std::io::sink())));
    let fallback = root.is_none().then(|| crate::fit::cache_root(env)).flatten();
    let root = root.or(fallback.as_deref());
    let mut told: Option<Instant> = None;
    let mut quiet = Quiet::new(Instant::now());
    // Without a cache to look at, or with one that cannot be seen, there is no sign of life to wait for.
    let mut watched = root.is_some();
    let status = loop {
        if cancel() {
            end(&mut child, group, limits, &rx);
            return Err(cancelled());
        }
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {}
            Err(e) => {
                end(&mut child, group, limits, &rx);
                return Err(ApiError::new(Code::Internal, format!("Runner's pull could not be followed: {e}")));
            }
        }
        if let Some(r) = root
            && told.is_none_or(|t| t.elapsed() >= limits.progress_every)
        {
            let now = held(r, &pinned.spec, &pinned.parts);
            progress(now.as_ref().map_or(0, |all| all.iter().fold(0, |sum, h| sum.saturating_add(h.bytes))));
            told = Some(Instant::now());
            match now {
                Some(all) => quiet.look(Instant::now(), all),
                None => watched = false,
            }
        }
        if watched && quiet.stalled(Instant::now(), limits) {
            end(&mut child, group, limits, &rx);
            return Err(ApiError::new(Code::DownloadFailed, "Runner's pull stalled. Retry the download.").retryable());
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let ended = Ended::from(status);
    if ended.code != Some(0) {
        let why = format!(
            "Runner could not fetch {target} ({ended}). What it said is not shown here, since it can name signed addresses; `runner --pull {target}` in a terminal shows it"
        );
        return Err(ApiError::new(Code::DownloadFailed, why).retryable());
    }
    let answer =
        rx.recv_timeout(Duration::from_secs(5)).map_err(|_| ApiError::new(Code::Internal, "Runner's pull left its output open"))?;
    if answer.len() as u64 > ANSWER_MAX {
        return Err(ApiError::new(Code::Internal, "Runner's pull wrote more than an answer"));
    }
    Ok(answer)
}

fn changed(part: &Listed, how: &str) -> ApiError {
    let why = format!("Runner fetched {} {how}, so it is not the file the fit read. What it fetched stays in Runner's cache", part.name);
    changed_model(why, true).with("file", part.name.as_str())
}

fn is_digest(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn matches_part(path: &str, folder: &str, name: &str) -> bool {
    let Some(dir) = path.strip_suffix(&format!("/{name}")) else { return false };
    if dir.ends_with(&format!("/{folder}")) {
        return true;
    }
    // A realpath on a case-insensitive volume uses the existing repository spelling.
    // Accept that spelling only when both directory entries identify the same directory.
    use std::os::unix::fs::MetadataExt;
    let actual = Path::new(dir);
    if !actual.is_absolute() || !actual.file_name().and_then(std::ffi::OsStr::to_str).is_some_and(|s| s.eq_ignore_ascii_case(folder)) {
        return false;
    }
    let expected = actual.with_file_name(folder);
    matches!((actual.symlink_metadata(), expected.symlink_metadata()), (Ok(a), Ok(b))
        if a.is_dir() && b.is_dir() && a.dev() == b.dev() && a.ino() == b.ino())
}

/// What Runner says it fetched, held against the parts: each one exactly once, nothing else, every size the
/// Hub's, and every digest the Hub's wherever the Hub has one. Returns the pull's result, and whether a part
/// was held to its size only.
pub fn verify(pinned: &Pinned, answer: &[u8]) -> Result<(Value, bool), ApiError> {
    let doc: Value =
        serde_json::from_slice(answer).map_err(|_| ApiError::new(Code::Internal, "Runner's pull wrote no answer that can be read"))?;
    let reported = doc["files"].as_array().ok_or_else(|| ApiError::new(Code::Internal, "Runner's pull answer names no files"))?;
    let folder = pinned.spec.repo.replace('/', "--");
    let parts = &pinned.parts;
    let mut found: Vec<Vec<&Value>> = vec![vec![]; parts.len()];
    for f in reported {
        let path = f["path"].as_str().unwrap_or("");
        let Some(at) = parts.iter().position(|p| matches_part(path, &folder, &p.name)) else {
            let why = "Runner fetched a file that is not one of the parts the fit read. What it fetched stays in Runner's cache";
            return Err(changed_model(why.into(), true));
        };
        found[at].push(f);
    }
    let (mut files, mut size_only) = (vec![], false);
    for (part, seen) in parts.iter().zip(&found) {
        let f = match seen.as_slice() {
            [f] => *f,
            [] => return Err(changed(part, "not at all")),
            more => return Err(changed(part, &format!("{} times", more.len()))),
        };
        let size = f["size_bytes"].as_u64();
        if part.size.is_some_and(|s| size != Some(s)) {
            return Err(changed(part, "with another size than the Hub's"));
        }
        let digest = f["sha256"].as_str().filter(|d| is_digest(d));
        let check = match &part.sha256 {
            Some(d) if digest == Some(d.as_str()) => "sha256",
            Some(_) => return Err(changed(part, "with other bytes than the Hub's digest")),
            None => {
                size_only = true;
                "size_only"
            }
        };
        files.push(json!({"name": part.name, "path": f["path"], "size_bytes": size, "sha256": digest, "check": check}));
    }
    if files.first().map(|f| &f["path"]) != Some(&doc["path"]) {
        return Err(changed_model("Runner's pull names another file to load than the first part".into(), true));
    }
    let result = json!({
        "model": pinned.spec.target(),
        "revision": pinned.revision,
        "path": doc["path"],
        // Sizes that the Hub listed, so a sum larger than a number holds is no sum.
        "size_bytes": files.iter().try_fold(0u64, |total, f| total.checked_add(f["size_bytes"].as_u64()?)),
        "check": if size_only { "size_only" } else { "sha256" },
        "files": files,
    });
    Ok((result, size_only))
}

#[cfg(test)]
mod tests {
    use super::*;

    const D1: &str = "1111111111111111111111111111111111111111111111111111111111111111";
    const D2: &str = "2222222222222222222222222222222222222222222222222222222222222222";

    fn pinned(parts: &[(&str, u64, Option<&str>)]) -> Pinned {
        Pinned {
            spec: hub::parse_spec("o/m:Q4").unwrap(),
            revision: "0123456789abcdef0123456789abcdef01234567".into(),
            parts: parts.iter().map(|(n, s, d)| Listed { name: n.to_string(), size: Some(*s), sha256: d.map(str::to_owned) }).collect(),
        }
    }

    fn part(bytes: u64, whole: bool) -> Held {
        Held { bytes, whole }
    }

    fn stall_limits() -> Limits {
        Limits { download_stall: Duration::from_secs(30), inventory_digest_timeout: Duration::from_secs(600), ..Limits::default() }
    }

    #[test]
    fn a_fetch_that_stops_gets_the_short_limit() {
        let (limits, t0) = (stall_limits(), Instant::now());
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut q = Quiet::new(t0);
        q.look(at(0), vec![part(0, false), part(0, false)]);
        q.look(at(1), vec![part(10, false), part(0, false)]);
        q.look(at(20), vec![part(10, false), part(0, false)]);
        assert!(!q.stalled(at(30), &limits));
        assert!(q.stalled(at(31), &limits));
    }

    /// Runner checks a whole part before it renames it, and a part already in the cache before it keeps it.
    #[test]
    fn a_whole_part_and_nothing_growing_gets_the_long_limit() {
        let (limits, t0) = (stall_limits(), Instant::now());
        let at = |s: u64| t0 + Duration::from_secs(s);
        // The first part just became whole and the second is still to come.
        let mut q = Quiet::new(t0);
        q.look(at(0), vec![part(0, false), part(0, false)]);
        q.look(at(1), vec![part(100, true), part(0, false)]);
        assert!(!q.stalled(at(500), &limits));
        assert!(q.stalled(at(601), &limits));
        // The second part then grows and stops: that is a fetch again.
        q.look(at(2), vec![part(100, true), part(5, false)]);
        assert!(q.stalled(at(32), &limits));
        // Every part whole: the last check.
        q.look(at(3), vec![part(100, true), part(50, true)]);
        assert!(!q.stalled(at(500), &limits));
    }

    /// A pull after an earlier one: the whole parts are checked first, while a `.part` from before sits still.
    /// Runner then removes that `.part` and fetches the part from the start, below what the cache held.
    #[test]
    fn a_part_fetched_again_is_a_sign_of_life_even_though_it_starts_lower() {
        let (limits, t0) = (stall_limits(), Instant::now());
        let at = |s: u64| t0 + Duration::from_secs(s);
        let mut q = Quiet::new(t0);
        q.look(at(0), vec![part(100, true), part(40, false)]);
        assert!(!q.stalled(at(300), &limits));
        q.look(at(300), vec![part(100, true), part(0, false)]);
        q.look(at(310), vec![part(100, true), part(10, false)]);
        assert!(!q.stalled(at(339), &limits));
        assert!(q.stalled(at(340), &limits));
    }

    #[test]
    fn a_part_with_the_hubs_size_on_its_way_is_whole_and_a_linked_folder_cannot_be_seen() {
        let root = tempfile::tempdir().unwrap();
        let spec = hub::parse_spec("o/m:Q4").unwrap();
        let parts = [
            Listed { name: "Q4/a.gguf".into(), size: Some(100), sha256: None },
            Listed { name: "Q4/b.gguf".into(), size: Some(50), sha256: None },
        ];
        // Nothing fetched yet: no folder, nothing held, and nothing hidden.
        assert_eq!(held(root.path(), &spec, &parts), Some(vec![Held::default(); 2]));
        let dir = root.path().join("o--m/Q4");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("a.gguf.part"), vec![0; 100]).unwrap();
        std::fs::write(dir.join("b.gguf.part"), vec![0; 20]).unwrap();
        assert_eq!(held(root.path(), &spec, &parts), Some(vec![part(100, true), part(20, false)]));
        std::fs::rename(dir.join("a.gguf.part"), dir.join("a.gguf")).unwrap();
        assert_eq!(held(root.path(), &spec, &parts), Some(vec![part(100, true), part(20, false)]));
        // The repository's folder as a link: what grows there cannot be seen.
        let elsewhere = root.path().join("elsewhere");
        std::fs::rename(root.path().join("o--m"), &elsewhere).unwrap();
        std::os::unix::fs::symlink(&elsewhere, root.path().join("o--m")).unwrap();
        assert_eq!(held(root.path(), &spec, &parts), None);
        assert_eq!(done_bytes(root.path(), &spec, &parts), 0);
    }

    #[test]
    fn cancelled_during_preflight_does_not_attempt_to_launch_runner() {
        let model = pinned(&[("model.gguf", 4, Some(D1))]);
        let absent = tempfile::tempdir().unwrap().path().join("no-runner");
        let err = run(&absent, &Env::new(), &Limits::default(), &model, None, &|| true, &|_| {}).unwrap_err();
        assert_eq!(err.code, Code::Cancelled);
    }

    fn answer(files: &[(&str, u64, &str)]) -> Vec<u8> {
        let all: Vec<Value> = files
            .iter()
            .map(|(n, s, d)| json!({"path": format!("/c/o--m/{n}"), "size_bytes": s, "sha256": d, "verification": "hub_sha256"}))
            .collect();
        json!({"path": all.first().map(|f| f["path"].clone()), "size_bytes": 0, "files": all}).to_string().into_bytes()
    }

    #[test]
    fn every_part_once_with_the_hubs_digest_is_what_passes() {
        let p = pinned(&[("Q4/M-00001-of-00002.gguf", 10, Some(D1)), ("Q4/M-00002-of-00002.gguf", 20, Some(D2))]);
        let (r, size_only) = verify(&p, &answer(&[("Q4/M-00001-of-00002.gguf", 10, D1), ("Q4/M-00002-of-00002.gguf", 20, D2)])).unwrap();
        assert!(!size_only);
        assert_eq!((&r["check"], &r["size_bytes"], &r["path"]), (&json!("sha256"), &json!(30), &json!("/c/o--m/Q4/M-00001-of-00002.gguf")));
        assert_eq!(r["files"][1]["check"], json!("sha256"));

        let refused = |files: &[(&str, u64, &str)]| verify(&p, &answer(files)).unwrap_err();
        // The same size and other bytes.
        let e = refused(&[("Q4/M-00001-of-00002.gguf", 10, D1), ("Q4/M-00002-of-00002.gguf", 20, D1)]);
        assert!(e.code == Code::ModelChanged && e.message.contains("other bytes than the Hub's digest"), "{e:?}");
        // A part missing, a part twice, a file that is no part, and another size.
        let e = refused(&[("Q4/M-00001-of-00002.gguf", 10, D1)]);
        assert!(e.code == Code::ModelChanged && e.message.contains("M-00002-of-00002.gguf not at all"), "{e:?}");
        let e =
            refused(&[("Q4/M-00001-of-00002.gguf", 10, D1), ("Q4/M-00001-of-00002.gguf", 10, D1), ("Q4/M-00002-of-00002.gguf", 20, D2)]);
        assert!(e.message.contains("M-00001-of-00002.gguf 2 times"), "{e:?}");
        let e = refused(&[("Q4/M-00001-of-00002.gguf", 10, D1), ("Q4/M-00002-of-00002.gguf", 20, D2), ("Q8/M.gguf", 5, D1)]);
        assert!(e.message.contains("not one of the parts"), "{e:?}");
        let e = refused(&[("Q4/M-00001-of-00002.gguf", 11, D1), ("Q4/M-00002-of-00002.gguf", 20, D2)]);
        assert!(e.message.contains("another size"), "{e:?}");
        // No digest from Runner where the Hub has one is no agreement.
        let e = refused(&[("Q4/M-00001-of-00002.gguf", 10, "unknown"), ("Q4/M-00002-of-00002.gguf", 20, D2)]);
        assert!(e.message.contains("other bytes"), "{e:?}");
    }

    #[test]
    fn a_part_without_a_digest_is_said_to_be_held_to_its_size_only() {
        let p = pinned(&[("M.gguf", 10, None)]);
        let (r, size_only) = verify(&p, &answer(&[("M.gguf", 10, D1)])).unwrap();
        assert!(size_only);
        assert_eq!(
            (&r["check"], &r["files"][0]["check"], &r["files"][0]["sha256"]),
            (&json!("size_only"), &json!("size_only"), &json!(D1))
        );
        // Its size still has to be the Hub's.
        assert!(verify(&p, &answer(&[("M.gguf", 9, D1)])).is_err());
    }

    #[test]
    fn only_a_volume_that_resolves_both_spellings_can_change_repository_case() {
        let root = tempfile::tempdir().unwrap();
        let actual = root.path().join("Org--Model");
        std::fs::create_dir(&actual).unwrap();
        let file = actual.join("Q4/model.gguf");
        let text = file.to_str().unwrap();
        assert_eq!(matches_part(text, "org--model", "Q4/model.gguf"), root.path().join("org--model").exists());
        assert!(!matches_part(text, "Org--Model", "Q4/MODEL.gguf"));
        assert!(!matches_part(text, "other--repo", "Q4/model.gguf"));
    }

    #[test]
    fn progress_counts_finished_parts_and_parts_on_their_way_and_follows_no_link() {
        let root = tempfile::tempdir().unwrap();
        let spec = hub::parse_spec("o/m:Q4").unwrap();
        let parts = [
            Listed { name: "Q4/a.gguf".into(), size: Some(100), sha256: None },
            Listed { name: "Q4/b.gguf".into(), size: Some(50), sha256: None },
            Listed { name: "Q4/c.gguf".into(), size: Some(70), sha256: None },
        ];
        // What a link leads to: a folder with every part whole.
        let elsewhere = root.path().join("elsewhere");
        std::fs::create_dir_all(elsewhere.join("Q4")).unwrap();
        for (name, n) in [("a.gguf", 100), ("b.gguf", 50), ("c.gguf", 70)] {
            std::fs::write(elsewhere.join("Q4").join(name), vec![0; n]).unwrap();
        }
        // The repository's folder as a link: nothing under it counts.
        std::os::unix::fs::symlink(&elsewhere, root.path().join("o--m")).unwrap();
        assert_eq!(done_bytes(root.path(), &spec, &parts), 0);
        // A real one, with its folder Q4 as a link: nothing counts either.
        std::fs::remove_file(root.path().join("o--m")).unwrap();
        let dir = root.path().join("o--m");
        std::fs::create_dir(&dir).unwrap();
        std::os::unix::fs::symlink(elsewhere.join("Q4"), dir.join("Q4")).unwrap();
        assert_eq!(done_bytes(root.path(), &spec, &parts), 0);
        // Real folders: a whole part, a part on its way, and a part that is a link to a file.
        std::fs::remove_file(dir.join("Q4")).unwrap();
        std::fs::create_dir(dir.join("Q4")).unwrap();
        std::fs::write(dir.join("Q4/a.gguf"), vec![0; 100]).unwrap();
        std::fs::write(dir.join("Q4/b.gguf.part"), vec![0; 20]).unwrap();
        std::os::unix::fs::symlink(elsewhere.join("Q4/c.gguf"), dir.join("Q4/c.gguf")).unwrap();
        assert_eq!(done_bytes(root.path(), &spec, &parts), 120);
        // A bad complete file can still be there during a replacement download.
        std::fs::write(dir.join("Q4/b.gguf"), vec![1; 50]).unwrap();
        assert_eq!(done_bytes(root.path(), &spec, &parts), 120);
        // The root itself is where the user keeps the cache, and may be a link.
        let linked_root = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(root.path(), linked_root.path().join("cache")).unwrap();
        assert_eq!(done_bytes(&linked_root.path().join("cache"), &spec, &parts), 120);
    }

    #[test]
    fn sizes_from_the_hub_that_no_number_holds_give_no_total() {
        let huge = u64::MAX / 2 + 1;
        let p = pinned(&[("Q4/M-00001-of-00002.gguf", huge, Some(D1)), ("Q4/M-00002-of-00002.gguf", huge, Some(D2))]);
        assert_eq!(listed_total(&p.parts), None);
        let (r, _) = verify(&p, &answer(&[("Q4/M-00001-of-00002.gguf", huge, D1), ("Q4/M-00002-of-00002.gguf", huge, D2)])).unwrap();
        assert_eq!(r["size_bytes"], Value::Null, "{r}");
        assert_eq!(listed_total(&pinned(&[("M.gguf", 10, None)]).parts), Some(10));
        assert_eq!(listed_total(&[Listed { name: "M.gguf".into(), size: None, sha256: None }]), None);
        // Progress counts what is here, and never more than the Hub's size, without overflow either.
        let root = tempfile::tempdir().unwrap();
        assert_eq!(done_bytes(root.path(), &p.spec, &p.parts), 0);
    }

    /// A group started as `pull::run` starts Runner, with its output read as there.
    fn group_of(script: &str) -> (Child, Pid, Receiver<Vec<u8>>) {
        let mut cmd = process::bare("/bin/sh");
        cmd.args(["-c", script]).process_group(0).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        let mut child = process::spawn(&mut cmd).unwrap();
        let mut out = child.stdout.take().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut b = vec![];
            let _ = out.read_to_end(&mut b);
            let _ = tx.send(b);
        });
        let group = Pid::from_raw(child.id() as i32);
        (child, group, rx)
    }

    fn pid_in(file: &Path) -> u32 {
        let started = Instant::now();
        loop {
            if let Some(pid) = std::fs::read_to_string(file).ok().and_then(|t| t.trim().parse().ok()) {
                return pid;
            }
            assert!(started.elapsed() < Duration::from_secs(5), "no pid in {}", file.display());
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// The end of a pull: a group that goes on SIGTERM ends at once; one that stays, with a child of its own, is
    /// killed after the grace. Every one of them is gone afterwards. Nothing in it is Linux's alone.
    #[test]
    fn an_end_gives_the_group_its_grace_and_then_kills_what_stays() {
        let limits = Limits { stop_kill_after: Duration::from_millis(800), ..Limits::default() };
        let dir = tempfile::tempdir().unwrap();

        let file = dir.path().join("quick");
        let (mut child, group, rx) = group_of(&format!("sleep 30 & echo $! > '{}'; wait", file.display()));
        let sleeper = pid_in(&file);
        let started = Instant::now();
        end(&mut child, group, &limits, &rx);
        assert!(started.elapsed() < Duration::from_millis(700), "{:?}", started.elapsed());

        let file = dir.path().join("stays");
        let (mut child2, group2, rx2) = group_of(&format!("trap '' TERM; sleep 30 & echo $! > '{}'; wait", file.display()));
        let stayer = pid_in(&file);
        let started = Instant::now();
        end(&mut child2, group2, &limits, &rx2);
        let took = started.elapsed();
        assert!(took >= Duration::from_millis(800) && took < Duration::from_secs(3), "{took:?}");

        for pid in [child.id(), sleeper, child2.id(), stayer] {
            let started = Instant::now();
            while process::alive(pid) {
                assert!(started.elapsed() < Duration::from_secs(3), "{pid} still runs");
                std::thread::sleep(Duration::from_millis(10));
            }
        }
    }
}
