//! No test installs, starts or ends anything in a home folder, or at a socket, that is not its own.
//!
//! Every program that a test starts is made here, by `tool` or `command`. Both begin with an empty environment,
//! so nothing of whoever runs the tests goes along: `DOJO_RUNNER_RUN_DIR` alone would lead a command to that
//! person's own supervisor, whatever `HOME` says. The supervisors inside the test process get the same
//! environment as a value (`env`).
//!
//! A test makes its homes with `new_home`, which leaves a word in each, and says of every file it puts there
//! that it did (`made`). Each time before something is used in a home, the side where that will happen is
//! asked, with the environment it will have: whose home it is, and, by `dojo-runner where`, which folders and
//! which socket the program itself would use. Every answer has to be the one that was asked for. Refused are
//! the home of the account, a home without this test's word, a run folder or a socket elsewhere, an answer that
//! is not whole, and, before the first use, a home that holds anything this test did not put there. It reads
//! only, and it lists nothing before the word is found: the account's own home can be large.
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::Mutex;

const WORD: &str = ".home-of-a-test";
const PATH: &str = "/usr/bin:/bin:/usr/sbin:/sbin";

#[derive(Default)]
struct Own {
    word: String,
    made: BTreeSet<String>,
    /// Something has been used in it. What lies there from then on is not looked at.
    used: bool,
}

static HOMES: Mutex<BTreeMap<PathBuf, Own>> = Mutex::new(BTreeMap::new());

fn with<T>(home: &Path, f: impl FnOnce(Option<&mut Own>) -> T) -> T {
    f(HOMES.lock().unwrap_or_else(|e| e.into_inner()).get_mut(home))
}

/// An empty folder that nobody had before.
pub fn new_home() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let word = format!("{}-{}", std::process::id(), dir.path().file_name().unwrap().to_string_lossy().trim_start_matches('.'));
    std::fs::write(dir.path().join(WORD), &word).unwrap();
    let own = Own { word, made: [WORD.to_string()].into(), used: false };
    HOMES.lock().unwrap_or_else(|e| e.into_inner()).insert(dir.path().into(), own);
    dir
}

/// This test puts `path` there, and the folders on the way to it.
pub fn made(home: &Path, path: &Path) {
    let inside = path.strip_prefix(home).unwrap_or_else(|_| panic!("{} is not in {}", path.display(), home.display()));
    with(home, |own| {
        let own = own.unwrap_or_else(|| panic!("{} is no home of this test", home.display()));
        own.made.extend(inside.ancestors().map(|p| p.to_string_lossy().into_owned()).filter(|p| !p.is_empty()));
    });
}

/// Where a test's programs keep their socket.
pub fn run_folder(home: &Path) -> PathBuf {
    home.join(".dojo/run")
}

/// All that a program gets which belongs to `home`.
pub fn env(home: &Path, run: &Path) -> BTreeMap<OsString, OsString> {
    let word = with(home, |own| own.map(|o| o.word.clone())).unwrap_or_default();
    let all: [(&str, &OsStr); 5] = [
        ("HOME", home.as_os_str()),
        ("DOJO_RUNNER_RUN_DIR", run.as_os_str()),
        ("PATH", PATH.as_ref()),
        ("SHELL", "/bin/sh".as_ref()),
        ("DOJO_RUNNER_TEST", word.as_ref()),
    ];
    all.into_iter().map(|(k, v)| (k.into(), v.into())).collect()
}

/// A program of the system, which has nothing to do with a home.
pub fn tool(program: impl AsRef<OsStr>) -> Command {
    let mut c = Command::new(program);
    c.env_clear().env("PATH", PATH);
    c
}

/// A program for `home`, whose supervisor has its socket in `run`. The test ends here if either is not its own.
pub fn command_in(home: &Path, run: &Path, program: impl AsRef<OsStr>) -> Command {
    try_command_in(home, run, program).unwrap_or_else(|e| panic!("nothing is started: {e}"))
}

/// The same for what cleans up, which has to go on when it is refused.
pub fn try_command_in(home: &Path, run: &Path, program: impl AsRef<OsStr>) -> Result<Command, String> {
    judge(home, run, ask_here(home, run))?;
    let mut c = tool(program);
    c.envs(env(home, run));
    Ok(c)
}

pub fn command(home: &Path, program: impl AsRef<OsStr>) -> Command {
    command_in(home, &run_folder(home), program)
}

/// What the side that will be used is asked, for a login shell that may be any: it stands inside `'...'` there,
/// so it has none of `'`, `\` and `!`. The account's home is compared as a place, and not as a name.
pub fn question() -> String {
    format!(
        r#"r=$(eval "echo ~$(id -un)"); echo "home $HOME"; echo "account $r"; if [ "$HOME" -ef "$r" ]; then echo "the same"; exit 0; fi; if [ -f "$HOME/{WORD}" ]; then echo "word $(cat "$HOME/{WORD}")"; "{}" where || exit 3; cd "$HOME" && find . -print && echo "all of it"; fi"#,
        super::DOJO_RUNNER
    )
}

/// Whether the answer is that of `home`, as this test made it, and of a program whose supervisor is in `run`.
pub fn judge(home: &Path, run: &Path, answer: Result<String, String>) -> Result<(), String> {
    let answer = answer?;
    let says = |begins: &str| answer.lines().find_map(|l| l.strip_prefix(begins)).unwrap_or_default();
    let (there, account) = (says("home "), says("account "));
    if answer.lines().any(|l| l == "the same")
        || there.is_empty()
        || there == account
        || Some(Path::new(there)) == std::env::home_dir().as_deref()
    {
        return Err(format!("it is the home of the account: {answer}"));
    }
    if !run.starts_with(home) || run.components().any(|c| c.as_os_str() == "..") {
        return Err(format!("the run folder {} is not in {}", run.display(), home.display()));
    }
    with(home, |own| {
        let own = own.ok_or_else(|| format!("{} is no home of this test", home.display()))?;
        if says("word ") != own.word || Path::new(there) != home {
            return Err(format!("{there} is not the home {} that this test made", home.display()));
        }
        for (what, is, must) in [
            ("records", says("runner "), home.join(".dojo/runner-control")),
            ("run folder", says("run "), run.to_path_buf()),
            ("socket", says("socket "), run.join("runner.sock")),
        ] {
            if Path::new(is) != must {
                return Err(format!("the {what} would be {is:?}, and not {}", must.display()));
            }
        }
        if answer.lines().last() != Some("all of it") {
            return Err(format!("the answer is not whole: {answer}"));
        }
        let strange: Vec<_> = answer.lines().filter_map(|l| l.strip_prefix("./")).filter(|l| !own.made.contains(*l)).collect();
        if !own.used && !strange.is_empty() {
            return Err(format!("{there} holds what this test did not put there: {strange:?}"));
        }
        own.used = true;
        Ok(())
    })
}

/// What a program said that was to answer the question.
pub fn heard(o: &Output) -> Result<String, String> {
    let said = String::from_utf8_lossy(&o.stdout).into_owned();
    if o.status.success() {
        Ok(said)
    } else {
        Err(format!("it could not be asked ({}): {said}{}", o.status, String::from_utf8_lossy(&o.stderr)))
    }
}

/// Ask here, with the environment that a program for `home` gets.
pub fn ask_here(home: &Path, run: &Path) -> Result<String, String> {
    let mut c = tool("/bin/sh");
    c.envs(env(home, run)).args(["-c", &question()]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    heard(&dojo_runner::process::spawn(&mut c).unwrap().wait_with_output().unwrap())
}

/// Whether something was used in `home`. For what cleans up after a test.
pub fn is_used(home: &Path) -> bool {
    with(home, |own| own.is_some_and(|o| o.used))
}

/// The end of the test, unless `home` is one that it may use.
pub fn clear(home: &Path) {
    let run = run_folder(home);
    judge(home, &run, ask_here(home, &run)).unwrap_or_else(|e| panic!("nothing is started: {e}"));
}

/// Spawn while port probes are excluded. Waiting for the command must happen
/// outside that lock because an in-process supervisor may need to start a child.
pub fn output(command: &mut Command) -> Output {
    command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    dojo_runner::process::spawn(command).unwrap().wait_with_output().unwrap()
}
