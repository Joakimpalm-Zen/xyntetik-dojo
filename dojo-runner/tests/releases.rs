//! Installing a Runner, against a file server on this machine.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::releases::{self, Source};
use dojo_runner::supervisor::Supervisor;
use serde_json::json;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

const S5: Duration = Duration::from_secs(5);

/// A whole release of one Runner, and its digest.
fn release(m: &Mirror, version: &str, program: &[u8]) -> String {
    m.release_of(version, asset(), program)
}

fn asset() -> &'static str {
    releases::asset().expect("Runner has a release for this machine")
}

/// A program that says this version, and otherwise is the fake Runner. Large enough to come in many pieces.
fn program(version: &str) -> Vec<u8> {
    let text = format!(
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'runner {version}'; exit; fi\nexec '{}' \"$@\"\n",
        fake_runner().display()
    );
    let mut b = text.into_bytes();
    b.extend(format!("# {}\n", "x".repeat(97)).repeat(20_000).bytes());
    b
}

/// A home with no Runner in it.
fn empty() -> (Home, Mirror) {
    let mut h = Home::new();
    std::fs::remove_dir_all(h.paths.versions()).unwrap();
    let m = Mirror::new();
    h.source = m.source();
    (h, m)
}

fn install(s: &Arc<Supervisor>, version: &str) -> Operation {
    done(s, &s.install(version).unwrap())
}

fn left(h: &Home) -> Vec<String> {
    let dir = std::fs::read_dir(h.paths.versions()).into_iter().flatten().flatten();
    dir.map(|e| e.file_name().into_string().unwrap()).collect()
}

#[test]
fn an_installed_version_is_checked_shown_and_used() {
    use Check::*;
    let (h, m) = empty();
    let digest = release(&m, "1.25.1", &program("1.25.1"));
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    assert_eq!(done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap()).error.unwrap().code, Code::NoBinary);
    let op = install(&s, "1.25.1");
    assert_eq!((op.kind, op.phase, op.target.as_str()), (Kind::Install, Phase::Done, "1.25.1"), "{:?}", op.error);
    let size = program("1.25.1").len() as u64;
    assert_eq!(op.progress, Some(Progress { done_bytes: size, total_bytes: Some(size) }));
    assert_eq!(left(&h), ["1.25.1"]);
    let i = serving(&s, "a");
    assert!(i.binary.unwrap().ends_with("versions/1.25.1/runner"));
    assert_eq!(i.binary_checks, [ReleaseSums], "this program has no digest for it, and says so by that");
    // Again: it is there, and is not fetched again.
    assert_eq!((install(&s, "1.25.1").phase, m.times(asset())), (Phase::Done, 1));
    s.shutdown(true).unwrap();

    // With a digest built in, both are checked. For what is there already, that needs no network.
    let built_in =
        |h: &mut Home| h.source.digests = BTreeMap::from([("1.25.1".into(), BTreeMap::from([(asset().into(), digest.clone())]))]);
    let checks = |h: &Home| releases::checks_of(&h.paths, &h.paths.versions().join("1.25.1/runner"));
    let (mut h2, mut h1) = (empty().0, h);
    h2.source = m.source();
    built_in(&mut h2);
    built_in(&mut h1);
    assert_eq!(install(&h2.supervisor(), "1.25.1").phase, Phase::Done);
    assert_eq!(checks(&h2), [ReleaseSums, BuiltInDigest]);
    let before = m.asked.lock().unwrap().len();
    assert_eq!(install(&h1.supervisor(), "1.25.1").phase, Phase::Done);
    assert_eq!((checks(&h1), m.asked.lock().unwrap().len()), (vec![ReleaseSums, BuiltInDigest], before));
}

#[test]
fn what_is_not_right_installs_nothing() {
    let (mut h, m) = empty();
    let good = program("1.25.1");
    let mut changed = good.clone();
    *changed.last_mut().unwrap() = b'!';
    for v in ["1.26.0", "1.26.1", "1.26.2", "1.26.3", "1.26.4", "1.26.5", "1.26.6"] {
        release(&m, v, &good);
    }
    m.put("1.26.0", asset(), Served::Whole(changed));
    m.put("1.26.1", "SHA256SUMS", Served::Whole(format!("{}  another\n", sha(&good)).into_bytes()));
    m.files.lock().unwrap().remove("v1.26.2/SHA256SUMS");
    m.put("1.26.3", asset(), Served::Cut(good.clone(), 700_000));
    // 1.26.4 is whole, and says that it is 1.25.1.
    m.put("1.26.5", "SHA256SUMS", Served::Whole(vec![b'x'; 70 << 10]));
    // The release and its checksum file agree, and what this program knows is another digest.
    h.source.digests = BTreeMap::from([("1.26.6".into(), BTreeMap::from([(asset().into(), "ab".repeat(32))]))]);
    let s = h.supervisor();
    for (v, code, says) in [
        ("1.26.0", Code::ChecksumMismatch, "is not what SHA256SUMS says"),
        ("1.26.1", Code::NotInChecksums, "does not name"),
        ("1.26.2", Code::NotFound, "SHA256SUMS does not exist"),
        ("1.26.3", Code::DownloadFailed, ""),
        ("1.26.4", Code::ChecksumMismatch, "says that it is 1.25.1"),
        ("1.26.5", Code::DownloadFailed, "larger than"),
        ("1.26.6", Code::ChecksumMismatch, "changed after this Dojo was built"),
    ] {
        let op = install(&s, v);
        let e = op.error.unwrap();
        assert!(op.phase == Phase::Failed && e.code == code && e.message.contains(says), "{v}: {e}");
        assert!(left(&h).is_empty(), "{v}: {:?}", left(&h));
    }
    assert!(!m.asked.lock().unwrap().iter().any(|p| p.contains("cdn/v1.26.6/runner")), "refused before the program is fetched");
    assert_eq!(s.install("1.24.0").unwrap_err().code, Code::BinaryTooOld);

    // Something else in the place of a version is nobody's to write over.
    let there = h.paths.versions().join("1.26.7/runner");
    release(&m, "1.26.7", &program("1.26.7"));
    std::fs::create_dir_all(there.parent().unwrap()).unwrap();
    std::fs::write(&there, "my own build").unwrap();
    assert_eq!(install(&s, "1.26.7").error.unwrap().code, Code::ChecksumMismatch);
    assert_eq!(std::fs::read_to_string(&there).unwrap(), "my own build");
}

#[test]
fn a_download_that_says_nothing_can_be_cancelled_and_does_not_last() {
    let (mut h, m) = empty();
    let p = program("1.25.1");
    release(&m, "1.25.1", &p);
    m.put("1.25.1", asset(), Served::Stalled(p.clone(), 300_000));
    let s = h.supervisor();
    let op = s.install("1.25.1").unwrap();
    until("it has begun", S5, || s.operation(&op.operation_id, false).unwrap().progress.is_some());
    assert_eq!(s.install("1.25.1").unwrap().operation_id, op.operation_id, "two are one");
    assert_eq!(left(&h), [".1.25.1.part"]);
    assert_eq!(s.shutdown(false).unwrap_err().code, Code::Busy);
    let t = Instant::now();
    s.cancel(&op.operation_id).unwrap();
    m.put("1.25.1", asset(), Served::Whole(p.clone()));
    // Asked for again at once, it waits for the first one to clear up.
    let again = install(&s, "1.25.1");
    assert_eq!((again.phase, done(&s, &op).phase), (Phase::Done, Phase::Cancelled), "{:?}", again.error);
    assert!(t.elapsed() < S5 && again.operation_id != op.operation_id);
    assert_eq!(left(&h), ["1.25.1"]);
    assert_eq!(s.cancel(&op.operation_id).unwrap().phase, Phase::Cancelled, "cancelled again, it is what it was");

    // Left alone, it gives up. And a shutdown does not wait for it.
    release(&m, "1.25.2", &p);
    m.put("1.25.2", asset(), Served::Stalled(p.clone(), 300_000));
    h.limits.download_stall = Duration::from_millis(400);
    let e = install(&h.supervisor(), "1.25.2").error.unwrap();
    assert!(e.code == Code::DownloadFailed && e.retryable, "{e}");
    let op = s.install("1.25.2").unwrap();
    until("it has begun", S5, || s.operation(&op.operation_id, false).unwrap().progress.is_some());
    let t = Instant::now();
    s.shutdown(true).unwrap();
    assert!(t.elapsed() < S5);
    assert_eq!(left(&h), ["1.25.1"]);

    // What a supervisor left that was killed in the middle goes when the next one starts.
    std::fs::create_dir_all(h.paths.versions().join(".1.25.3.part")).unwrap();
    std::fs::create_dir_all(h.paths.versions().join(".mine.part")).unwrap();
    h.supervisor();
    let mut now = left(&h);
    now.sort();
    assert_eq!(now, [".mine.part", "1.25.1"]);
}

#[test]
fn a_new_version_is_found_and_used_from_the_next_start_on() {
    let (h, m) = empty();
    release(&m, "1.25.1", &program("1.25.1"));
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    install(&s, "1.25.1");
    serving(&s, "a");
    let pid = instance(&s, "a").pid;
    assert!(instance(&s, "a").restart_needed.is_empty());
    let day = Duration::from_secs(86_400);
    let first = s.version_check(day).unwrap();
    assert_eq!(first["version"], json!("1.25.1"));
    assert_eq!(first["built_in_digest"], json!(false), "a mirror cannot inherit a pin from the version string");
    assert_eq!(first["size_bytes"], json!(null));
    assert_eq!(s.versions()["offers"], json!([]));
    release(&m, "1.25.2", &program("1.25.2"));
    assert_eq!(s.version_check(day).unwrap()["version"], json!("1.25.1"), "asked once a day");
    let v = s.version_check(Duration::ZERO).unwrap();
    assert_eq!((&v["version"], &v["installed"]), (&json!("1.25.2"), &json!(false)));
    assert_eq!(v["url"], json!(format!("{}/owner/runner/releases/tag/v1.25.2", m.base)));

    install(&s, "1.25.2");
    assert_eq!(s.version_check(day).unwrap()["installed"], json!(true));
    let i = instance(&s, "a");
    assert_eq!((i.pid, i.restart_needed), (pid, vec!["version".to_string()]), "what runs is not touched");
    let binary = |v: &str| json!(h.paths.versions().join(v).join("runner").canonicalize().unwrap());
    let all = s.versions();
    assert_eq!((&all["selected"], &all["next_start"]), (&json!(null), &binary("1.25.2")));
    assert_eq!(all["versions"][0]["binary_checks"], json!(["release_sums"]));

    let all = s.version_select("1.25.1").unwrap();
    assert_eq!((&all["selected"], &all["next_start"]), (&json!("1.25.1"), &binary("1.25.1")));
    assert!(instance(&s, "a").restart_needed.is_empty());
    for (which, code) in [("1.25.9", Code::NotFound), ("../1.25.1", Code::NotFound), ("", Code::NotFound)] {
        assert_eq!(s.version_select(which).unwrap_err().code, code, "{which}");
    }
    s.version_select("newest").unwrap();
    assert_eq!(s.versions()["selected"], json!(null));
    assert_eq!(done(&s, &s.stop(Kind::Restart, "a", true, None).unwrap()).phase, Phase::Done);
    assert!(instance(&s, "a").binary.unwrap().contains("1.25.2"));
    s.shutdown(true).unwrap();
}

/// The real file of the release through the same server, against the digest in this program.
#[test]
#[ignore = "SKIPPED unless asked for: it needs DOJO_TEST_RUNNER, the released file"]
fn the_real_release_passes_both_checks() {
    let runner = needs("DOJO_TEST_RUNNER");
    let (mut h, m) = empty();
    let bytes = std::fs::read(Path::new(&runner)).unwrap();
    release(&m, "1.25.1", &bytes);
    h.source.digests = Source::shipped().digests;
    let t = Instant::now();
    let op = install(&h.supervisor(), "1.25.1");
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    eprintln!("installed {} bytes in {:?}", op.progress.unwrap().done_bytes, t.elapsed());
    assert_eq!(releases::checks_of(&h.paths, &h.paths.versions().join("1.25.1/runner")), [Check::ReleaseSums, Check::BuiltInDigest]);
}

/// What was checked was a file, and not the place where it lies.
#[test]
fn the_checks_belong_to_the_bytes_that_passed_them() {
    let (h, m) = empty();
    let bytes = program("1.25.1");
    release(&m, "1.25.1", &bytes);
    let s = h.supervisor();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    let runner = h.paths.versions().join("1.25.1/runner");
    let record = runner.with_file_name("installed.json");
    assert_eq!(releases::checks_of(&h.paths, &runner), [Check::ReleaseSums]);
    // Touched, and still the same.
    std::fs::File::options().append(true).open(&runner).unwrap().set_modified(std::time::SystemTime::now()).unwrap();
    assert_eq!(releases::checks_of(&h.paths, &runner), [Check::ReleaseSums]);
    // The same record beside another program: in a folder of the PATH, and in its own after a replacement.
    let elsewhere = h.dir.path().join("bin");
    std::fs::create_dir(&elsewhere).unwrap();
    for f in [&runner, &record] {
        std::fs::copy(f, elsewhere.join(f.file_name().unwrap())).unwrap();
    }
    assert_eq!(releases::checks_of(&h.paths, &elsewhere.join("runner")), [], "Dojo did not install that one");
    // Nor one in a folder that is called like the version, with the same bytes.
    let alike = elsewhere.join("1.25.1");
    std::fs::create_dir(&alike).unwrap();
    for f in [&runner, &record] {
        std::fs::copy(f, alike.join(f.file_name().unwrap())).unwrap();
    }
    assert_eq!(releases::checks_of(&h.paths, &alike.join("runner")), [], "nor that one");
    std::fs::write(&runner, [&bytes[..], b"x"].concat()).unwrap();
    assert_eq!(releases::checks_of(&h.paths, &runner), []);
    // It is put back by hand, with a record of another file that had passed more.
    std::fs::write(&runner, &bytes).unwrap();
    let other = json!({"version": "1.25.1", "sha256": "0".repeat(64), "checks": ["release_sums", "built_in_digest"], "installed_at": "x"});
    std::fs::write(&record, other.to_string()).unwrap();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    assert_eq!(releases::checks_of(&h.paths, &runner), [Check::ReleaseSums], "only what this file has passed");
    s.shutdown(true).unwrap();
}

/// A version's folder that is a link: what lies behind it is not Dojo's, whatever record is there. It can be used.
#[test]
fn a_version_behind_a_link_has_passed_nothing_and_is_not_written_to() {
    let (h, m) = empty();
    release(&m, "1.25.1", &program("1.25.1"));
    let s = h.supervisor();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    let (its, theirs) = (h.paths.versions().join("1.25.1"), h.dir.path().join("theirs/1.25.1"));
    let listed = || s.versions()["versions"][0].clone();
    assert_eq!(listed()["binary_checks"], json!(["release_sums"]));
    std::fs::create_dir(theirs.parent().unwrap()).unwrap();
    std::fs::rename(&its, &theirs).unwrap();
    std::os::unix::fs::symlink(&theirs, &its).unwrap();
    assert_eq!((listed()["version"].clone(), listed()["binary_checks"].clone()), (json!("1.25.1"), json!([])));
    assert_eq!(releases::checks_of(&h.paths, &its.join("runner")), []);
    // The same bytes as the release. That is said, and their record stays as they have it.
    std::fs::write(theirs.join("installed.json"), "theirs").unwrap();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    assert_eq!(std::fs::read_to_string(theirs.join("installed.json")).unwrap(), "theirs");
    // The program alone is a link.
    std::fs::remove_file(&its).unwrap();
    std::fs::create_dir(&its).unwrap();
    std::fs::rename(theirs.join("runner"), theirs.join("other")).unwrap();
    std::os::unix::fs::symlink(theirs.join("other"), its.join("runner")).unwrap();
    assert_eq!(releases::checks_of(&h.paths, &its.join("runner")), []);
    s.shutdown(true).unwrap();
    // All of them on a larger disk, with a link to there: that is Dojo's folder still.
    let (h, m) = empty();
    release(&m, "1.25.1", &program("1.25.1"));
    std::fs::create_dir_all(h.dir.path().join("disk")).unwrap();
    std::fs::create_dir_all(h.paths.versions().parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(h.dir.path().join("disk"), h.paths.versions()).unwrap();
    [h.dir.path().join("disk"), h.paths.versions()].iter().for_each(|p| h.made(p));
    let s = h.supervisor();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    assert_eq!(s.versions()["versions"][0]["binary_checks"], json!(["release_sums"]));
    s.shutdown(true).unwrap();
}

/// The folder is Dojo's, and one of the two files of its record is a link, or nothing that could be read.
#[test]
fn a_record_is_neither_read_nor_written_through_a_link() {
    let (h, m) = empty();
    release(&m, "1.25.1", &program("1.25.1"));
    let s = h.supervisor();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    let folder = h.paths.versions().join("1.25.1");
    let (record, part) = (folder.join("installed.json"), folder.join("installed.part"));
    let theirs = h.dir.path().join("theirs.json");
    let checks = || releases::checks_of(&h.paths, &folder.join("runner"));
    let refused = |name: &str| {
        let e = install(&s, "1.25.1").error.expect("it cannot be recorded");
        assert!(e.message.contains(name) && e.message.contains("left as it is"), "{e}");
    };
    assert_eq!(checks(), [Check::ReleaseSums]);
    // The same record, word for word, behind a link: it is not this folder's.
    std::fs::rename(&record, &theirs).unwrap();
    let text = std::fs::read_to_string(&theirs).unwrap();
    std::os::unix::fs::symlink(&theirs, &record).unwrap();
    assert_eq!(checks(), []);
    refused("installed.json");
    assert_eq!((std::fs::read_link(&record).unwrap(), std::fs::read_to_string(&theirs).unwrap()), (theirs.clone(), text.clone()));
    std::fs::remove_file(&record).unwrap();
    // The file that becomes the record. Writing to it would empty theirs first.
    std::os::unix::fs::symlink(&theirs, &part).unwrap();
    refused("installed.part");
    assert_eq!((std::fs::read_link(&part).unwrap(), std::fs::read_to_string(&theirs).unwrap()), (theirs, text));
    std::fs::remove_file(&part).unwrap();
    // A pipe that nobody writes to. Whoever opens it like a file waits for ever.
    nix::unistd::mkfifo(&record, nix::sys::stat::Mode::S_IRWXU).unwrap();
    let began = Instant::now();
    assert_eq!(checks(), []);
    refused("installed.json");
    assert!(began.elapsed() < S5);
    std::fs::remove_file(&record).unwrap();
    assert_eq!((install(&s, "1.25.1").phase, checks()), (Phase::Done, vec![Check::ReleaseSums]));
    s.shutdown(true).unwrap();
}

/// The name that a download takes for its folder. Only a folder there can be one that an earlier download left.
#[test]
fn a_file_or_a_link_where_a_download_would_go_stays() {
    let (h, m) = empty();
    release(&m, "1.25.1", &program("1.25.1"));
    let s = h.supervisor();
    let (part, theirs) = (h.paths.versions().join(".1.25.1.part"), h.dir.path().join("theirs"));
    std::fs::create_dir_all(h.paths.versions()).unwrap();
    std::fs::create_dir(&theirs).unwrap();
    std::fs::write(theirs.join("notes"), "theirs").unwrap();
    let refused = || {
        let e = install(&s, "1.25.1").error.expect("it has no place");
        assert!(e.message.contains(".1.25.1.part") && e.message.contains("left as it is"), "{e}");
        assert_eq!((left(&h), m.times(asset())), (vec![".1.25.1.part".to_string()], 0));
    };
    std::os::unix::fs::symlink(&theirs, &part).unwrap();
    refused();
    assert_eq!(std::fs::read_link(&part).unwrap(), theirs);
    assert_eq!(std::fs::read_dir(&theirs).unwrap().count(), 1);
    std::fs::remove_file(&part).unwrap();
    std::fs::write(&part, "theirs").unwrap();
    refused();
    assert_eq!(std::fs::read_to_string(&part).unwrap(), "theirs");
    std::fs::remove_file(&part).unwrap();
    std::fs::create_dir(&part).unwrap();
    std::fs::write(part.join("runner"), "half of it").unwrap();
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    assert_eq!(left(&h), ["1.25.1"]);
    s.shutdown(true).unwrap();
}

#[test]
fn a_file_that_is_named_twice_with_two_digests_is_refused() {
    let (h, m) = empty();
    let bytes = std::fs::read(fake_runner()).unwrap();
    let digest = release(&m, "1.25.1", &bytes);
    let (name, sums) = (asset(), format!("{digest}  {}\n", asset()));
    m.put("1.25.1", "SHA256SUMS", Served::Whole(format!("{}  {name}\n{sums}", "0".repeat(64)).into_bytes()));
    let s = h.supervisor();
    let o = install(&s, "1.25.1");
    assert_eq!(o.error.map(|e| e.code), Some(Code::NotInChecksums));
    // The same line twice says one thing.
    m.put("1.25.1", "SHA256SUMS", Served::Whole(format!("{sums}{sums}").into_bytes()));
    assert_eq!(install(&s, "1.25.1").phase, Phase::Done);
    s.shutdown(true).unwrap();
}

/// Where Dojo's earlier Runner pane kept its Runner: `~/.dojo/runner/runner`.
fn earlier(h: &Home) -> std::path::PathBuf {
    h.paths.local_folder().join("runner")
}

/// The earlier Runner executable: open to its group, as the usual umask leaves a file.
fn put_earlier(h: &Home, bytes: &[u8]) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let at = earlier(h);
    std::fs::create_dir_all(at.parent().unwrap()).unwrap();
    std::fs::write(&at, bytes).unwrap();
    std::fs::set_permissions(&at, std::fs::Permissions::from_mode(0o775)).unwrap();
    h.made(&at);
    at
}

/// A Runner that leaves a word in `marker` each time it is run at all.
fn marking(version: &str, marker: &Path) -> Vec<u8> {
    let mut b = format!("#!/bin/sh\necho ran >> '{}'\n", marker.display()).into_bytes();
    b.extend(program(version));
    b
}

fn pinned(h: &mut Home, version: &str, bytes: &[u8]) {
    h.source.digests.insert(version.into(), BTreeMap::from([(asset().into(), sha(bytes))]));
}

#[test]
fn the_earlier_runner_is_copied_in_when_this_program_knows_its_bytes() {
    use Check::*;
    let (mut h, _m) = empty();
    let bytes = program("1.25.1");
    let at = put_earlier(&h, &bytes);
    pinned(&mut h, "1.25.1", &bytes);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let listed = s.versions();
    assert_eq!(listed["earlier"]["version"], json!("1.25.1"), "{listed}");
    assert_eq!(listed["earlier"]["usable"], json!(true));
    assert!(left(&h).is_empty(), "a look copies nothing");

    let i = serving(&s, "a");
    assert!(i.binary.unwrap().ends_with("versions/1.25.1/runner"));
    assert_eq!(i.binary_checks, [BuiltInDigest]);
    assert_eq!(left(&h), ["1.25.1"]);
    // The copy is private, and what was there is left as it was.
    use std::os::unix::fs::PermissionsExt;
    let copy = h.paths.versions().join("1.25.1/runner");
    assert_eq!(std::fs::metadata(&copy).unwrap().permissions().mode() & 0o077, 0);
    assert_eq!((std::fs::read(&at).unwrap(), std::fs::metadata(&at).unwrap().permissions().mode() & 0o777), (bytes, 0o775));
    assert_eq!(s.versions()["next_start"], json!(copy.canonicalize().unwrap()));
    s.shutdown(true).unwrap();
}

#[test]
fn an_earlier_runner_that_this_program_does_not_know_is_never_run() {
    let (h, _m) = empty();
    let marker = h.dir.path().join("ran");
    put_earlier(&h, &marking("1.25.1", &marker));
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let e = done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap()).error.unwrap();
    assert_eq!(e.code, Code::NoBinary);
    assert!(e.message.contains("no Runner is installed") && e.message.contains("digest"), "{e}");
    assert_eq!(s.versions()["earlier"]["usable"], json!(false));
    assert!(left(&h).is_empty(), "{:?}", left(&h));
    assert!(!marker.exists(), "it was run");
    s.shutdown(true).unwrap();
}

#[test]
fn a_link_or_a_strangers_file_at_the_earlier_place_is_not_taken() {
    let (mut h, _m) = empty();
    let bytes = program("1.25.1");
    pinned(&mut h, "1.25.1", &bytes);
    let real = h.dir.path().join("elsewhere");
    std::fs::write(&real, &bytes).unwrap();
    h.made(&real);
    let at = earlier(&h);
    std::fs::create_dir_all(at.parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(&real, &at).unwrap();
    h.made(&at);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let e = done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap()).error.unwrap();
    assert!(e.code == Code::NoBinary && e.message.contains("link"), "{e}");
    assert!(left(&h).is_empty());
    s.shutdown(true).unwrap();
}

#[test]
fn a_chosen_or_installed_runner_comes_before_the_earlier_one() {
    let (mut h, m) = empty();
    let marker = h.dir.path().join("ran");
    let bytes = marking("1.25.2", &marker);
    put_earlier(&h, &bytes);
    pinned(&mut h, "1.25.2", &bytes);
    h.profile("a", json!({}), json!({}));
    // The PATH, chosen and empty, stays the choice.
    std::fs::write(h.paths.selected(), "path").unwrap();
    h.made(&h.paths.selected());
    let s = h.supervisor();
    let e = done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap()).error.unwrap();
    assert!(e.code == Code::NoBinary && e.message.contains("PATH"), "{e}");
    assert!(left(&h).is_empty() && !marker.exists());
    s.version_select("newest").unwrap();
    // An installed version is used as it is.
    release(&m, "1.25.1", &program("1.25.1"));
    install(&s, "1.25.1");
    assert!(serving(&s, "a").binary.unwrap().ends_with("versions/1.25.1/runner"));
    assert_eq!(left(&h), ["1.25.1"]);
    assert!(!marker.exists());
    s.shutdown(true).unwrap();
}

#[test]
fn the_earlier_runner_and_the_remembered_model_come_back_before_any_start() {
    let (mut h, _m) = empty();
    let name = "model-Q8_0.gguf";
    let model = h.dir.path().join(name);
    std::fs::write(&model, "model").unwrap();
    h.made(&model);
    let cached = json!({"schema_version": "xyntetik.runner.cached.v1", "models": [{"repo": "org/base", "path": model,
        "complete": true, "auxiliary": false, "files": [{"path": model, "relative_path": name}]}], "errors": []});
    // The picker's Runner, which knows its cache, and the picker's choice beside it.
    let bytes = format!(
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'runner 1.25.1'; exit; fi\nif [ \"$1\" = cached ]; then echo '{cached}'; exit; fi\nexec '{}' \"$@\"\n",
        fake_runner().display()
    );
    put_earlier(&h, bytes.as_bytes());
    pinned(&mut h, "1.25.1", bytes.as_bytes());
    for (file, text) in [("model", "org/base:Q8_0\n"), ("context", "32768\n")] {
        let at = h.paths.local_folder().join(file);
        std::fs::write(&at, text).unwrap();
        h.made(&at);
    }
    let s = h.supervisor();
    let got = s.import_previous().unwrap();
    assert_eq!(got["imported"], json!(true), "{got}");
    assert_eq!(left(&h), ["1.25.1"]);
    let roles = s.status().unwrap();
    assert_eq!(serde_json::to_value(&roles).unwrap()["roles"]["roles"]["primary"]["profile_id"], json!("previous"));
    assert_eq!(std::fs::read_to_string(h.paths.local_folder().join("model")).unwrap(), "org/base:Q8_0\n", "the old files stay");
    s.shutdown(true).unwrap();
}

#[test]
fn earlier_runner_paths_need_not_be_utf8_to_be_shown() {
    use std::os::unix::ffi::OsStrExt;
    let at = Path::new(std::ffi::OsStr::from_bytes(b"home-\xff/runner"));
    let earlier = releases::Earlier { path: at.into(), version: None, usable: false, reason: None };
    assert_eq!(json!(earlier)["path"], at.to_string_lossy().as_ref());
}

// The macOS filesystem rejects invalid UTF-8 before any of these paths can be created.
#[cfg(target_os = "linux")]
#[test]
fn version_and_status_paths_can_contain_non_utf8_bytes() {
    use std::os::unix::ffi::OsStrExt;
    let (h, _mirror) = empty();
    let dir = h.dir.path().join(std::ffi::OsStr::from_bytes(b"home-\xff"));
    let paths = dojo_runner::setup::Paths { runner: dir.join("runner-control"), run: dir.join("run") };
    paths.prepare().unwrap();
    let earlier = releases::earlier_place(&paths);
    std::fs::create_dir_all(earlier.parent().unwrap()).unwrap();
    std::fs::write(&earlier, "unknown").unwrap();
    let s = Supervisor::new(paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), h.outside());
    assert_eq!(s.versions()["earlier"]["path"], earlier.to_string_lossy().as_ref());
    let binary = paths.versions().join("1.25.1/runner");
    std::fs::create_dir_all(binary.parent().unwrap()).unwrap();
    std::fs::write(&binary, "runner").unwrap();
    let list = s.versions();
    assert_eq!(list["versions"][0]["binary"], binary.to_string_lossy().as_ref());
    assert_eq!(list["next_start"], binary.canonicalize().unwrap().to_string_lossy().as_ref());
    assert!(s.status().is_ok());
    s.shutdown(true).unwrap();
}

#[test]
fn the_runner_tab_reports_the_earlier_version_without_copying_or_running_it() {
    let (mut h, _mirror) = empty();
    let marker = h.dir.path().join("ran");
    let bytes = marking("1.25.1", &marker);
    put_earlier(&h, &bytes);
    pinned(&mut h, "1.25.1", &bytes);
    h.profile("saved", json!({}), json!({}));
    let s = h.supervisor();
    let list = s.model_choices().unwrap();
    assert_eq!(list["earlier_runner"], "1.25.1");
    assert!(list["runner_version"].is_null());
    assert!(!list["errors"].to_string().contains("no Runner is installed"));
    let ask = serde_json::from_value(json!({"profile_id":"saved"})).unwrap();
    let preview = s.fit_preview_until(&ask, &|| false).unwrap();
    assert_eq!(preview["answer"], "incomplete");
    assert!(preview["missing"][0]["message"].as_str().unwrap().contains("1.25.1"));
    assert!(left(&h).is_empty() && !marker.exists());
    s.version_select("path").unwrap();
    assert!(s.model_choices().unwrap()["earlier_runner"].is_null());
    assert!(left(&h).is_empty() && !marker.exists());
    s.shutdown(true).unwrap();
}

#[test]
fn the_version_list_tells_one_story_about_the_earlier_runner() {
    let (mut h, m) = empty();
    let bytes = program("1.25.1");
    put_earlier(&h, &bytes);
    pinned(&mut h, "1.25.1", &bytes);
    let s = h.supervisor();
    // Only the earlier one: the next start copies it in, and nothing is wrong.
    let v = s.versions();
    assert_eq!((&v["next_start"], &v["error"], &v["earlier"]["usable"]), (&json!(null), &json!(null), &json!(true)), "{v}");
    // A choice comes first, and then the earlier one is no part of the answer.
    s.version_select("path").unwrap();
    let v = s.versions();
    assert!(v["error"]["message"].as_str().unwrap().contains("PATH") && v["earlier"].is_null(), "{v}");
    s.version_select("newest").unwrap();
    // So does an installed version.
    release(&m, "1.25.2", &program("1.25.2"));
    install(&s, "1.25.2");
    let v = s.versions();
    assert!(v["next_start"].as_str().unwrap().ends_with("1.25.2/runner") && v["earlier"].is_null() && v["error"].is_null(), "{v}");
    s.shutdown(true).unwrap();

    // One that is not known: the refusal says both what is missing and why the earlier one is not used.
    let (h, _m) = empty();
    put_earlier(&h, &program("1.25.1"));
    let s = h.supervisor();
    let v = s.versions();
    let said = v["error"]["message"].as_str().unwrap();
    assert!(said.contains("no Runner is installed") && said.contains("digest") && v["next_start"].is_null(), "{v}");
    assert_eq!(v["earlier"]["usable"], json!(false));
    s.shutdown(true).unwrap();
}

#[test]
fn the_earlier_runner_is_not_read_through_a_linked_folder() {
    let (mut h, _m) = empty();
    let bytes = program("1.25.1");
    pinned(&mut h, "1.25.1", &bytes);
    let real = h.dir.path().join("elsewhere");
    std::fs::create_dir(&real).unwrap();
    std::fs::write(real.join("runner"), &bytes).unwrap();
    h.made(&real.join("runner"));
    let folder = h.paths.local_folder();
    std::os::unix::fs::symlink(&real, &folder).unwrap();
    h.made(&folder);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let v = s.versions();
    assert!(v["earlier"]["reason"].as_str().unwrap().contains("link"), "{v}");
    let e = done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap()).error.unwrap();
    assert!(e.code == Code::NoBinary && e.message.contains("link"), "{e}");
    assert!(left(&h).is_empty());
    s.shutdown(true).unwrap();
}

#[test]
fn a_folder_swapped_for_a_link_to_itself_is_seen_at_the_next_look() {
    let (mut h, _m) = empty();
    let bytes = program("1.25.1");
    put_earlier(&h, &bytes);
    pinned(&mut h, "1.25.1", &bytes);
    let s = h.supervisor();
    assert_eq!(s.versions()["earlier"]["usable"], json!(true));
    // The same folder, the same file and its inode, now behind a link in the folder's place.
    let folder = h.paths.local_folder();
    let moved = h.dir.path().join("moved");
    std::fs::rename(&folder, &moved).unwrap();
    std::os::unix::fs::symlink(&moved, &folder).unwrap();
    h.made(&moved.join("runner"));
    let v = s.versions();
    assert_eq!(v["earlier"]["usable"], json!(false), "{v}");
    assert!(v["earlier"]["reason"].as_str().unwrap().contains("link"), "{v}");
    s.shutdown(true).unwrap();
}
