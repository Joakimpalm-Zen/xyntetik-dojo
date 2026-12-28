//! The local override: a file the user writes by hand, `local` in the folder beside the supervisor's own
//! (`~/.dojo/runner/local`), with one `file=`, `args=` and `env=` line each. It is the only way to give Runner an
//! argument that Dojo has no field for. While it is there, Primary serves it in place of its profile or its
//! attached server; no other role and no other instance is touched.
//!
//! The controller reads this file and never writes its contents. The two
//! toggles rename it to `local.saved` and back, and refuse when the other name is taken: the system's rename that
//! does not replace, so no file the user wrote is ever overwritten, and a crash leaves one name or the other.
//!
//! What it holds is the user's and may be private: the values of `env=` are never shown, kept or logged, and of
//! `args=` only the names of Runner's own options and their number or word values are shown. A refusal names a
//! line and what is wrong with it, never what it holds.
use crate::contract::{ApiError, Code};
use crate::setup::{Open, Paths, open_own};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::ffi::OsString;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

/// The longest override that is read. Three lines; a file far longer is not one.
const OVERRIDE_MAX: u64 = 64 << 10;

/// Words that the supervisor gives Runner itself. An override that sets one is refused.
const OURS: [&str; 8] = ["-m", "--model", "-hf", "--hf", "--serve", "--port", "--tray", "--parent-pid"];

/// What is shown in place of a value that stays private.
pub const PRIVATE: &str = "(private)";

/// A local override that can be served.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Override {
    /// The model file: an absolute path to a regular file.
    pub file: PathBuf,
    /// Runner's serve arguments, as words.
    pub args: Vec<String>,
    /// Runner's environment over the start's.
    pub env: Vec<(String, String)>,
    /// Of the whole text, so that a running instance can be told that the file changed since its start.
    pub digest: String,
}

/// What lies under the name `local`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Found {
    Absent,
    Active(Override),
    /// It is there and cannot be served, for this reason. Nothing else is served in its place.
    Invalid(String),
}

impl Override {
    /// Runner's arguments: the supervisor's words first, then the model, then the override's words.
    pub fn arguments(&self, port: u16, parent: u32) -> Vec<OsString> {
        let mut a: Vec<OsString> =
            vec!["--serve".into(), "--port".into(), port.to_string().into(), "--parent-pid".into(), parent.to_string().into()];
        a.push("-m".into());
        a.push(self.file.clone().into());
        a.extend(self.args.iter().map(OsString::from));
        a
    }

    /// What may be shown of it: the file, the arguments with their private values hidden, and the names of the
    /// variables.
    pub fn shown(&self) -> Value {
        json!({
            "file": self.file,
            "args": shown_args(&self.args),
            "env_names": self.env.iter().map(|(name, _)| name.as_str()).collect::<Vec<_>>(),
        })
    }

    /// Whether it holds anything that is not shown: a variable, or an argument shown as private. Runner may print
    /// such a value, so its output is not kept for a start from it.
    pub fn has_private(&self) -> bool {
        !self.env.is_empty() || shown_args(&self.args).iter().any(|w| w.contains(PRIVATE))
    }

    /// Where the model file is now, by what a look tells: to see that it did not change between two looks.
    pub fn model_stamp(&self) -> Stamp {
        stamp(&self.file)
    }

    /// The arguments as they are kept in the records: the shown form, with the private values left out.
    pub fn recorded(&self, port: u16, parent: u32) -> Vec<String> {
        let mut a: Vec<String> =
            ["--serve", "--port", &port.to_string(), "--parent-pid", &parent.to_string(), "-m"].map(String::from).to_vec();
        a.push(self.file.to_string_lossy().into_owned());
        a.extend(shown_args(&self.args));
        a
    }
}

/// How a value of one of Runner's options is told safe to show.
#[derive(Clone, Copy)]
enum Takes {
    /// The option takes no value.
    Switch,
    /// A whole number.
    Number,
    /// A number with or without a fraction.
    Decimal,
    /// One of these words, or a number when `number` is set.
    Words(&'static [&'static str], bool),
    /// Free text or a path: the name is shown, the value is not.
    Private,
}

/// Runner's serving options whose values are numbers or words of its own, as its manual lists them.
const KNOWN: &[(&str, Takes)] = &[
    ("-c", Takes::Number),
    ("--context", Takes::Number),
    ("-b", Takes::Number),
    ("-t", Takes::Number),
    ("-s", Takes::Number),
    ("-n", Takes::Number),
    ("-v", Takes::Switch),
    ("--parallel", Takes::Number),
    ("--ttl", Takes::Number),
    ("--top-k", Takes::Number),
    ("--reasoning-budget", Takes::Number),
    ("--draft-k", Takes::Number),
    ("--hot-experts", Takes::Number),
    ("--mtp-vocab", Takes::Number),
    ("--vram-priority", Takes::Number),
    ("--wait-for-vram", Takes::Number),
    ("--temp", Takes::Decimal),
    ("--top-p", Takes::Decimal),
    ("--min-p", Takes::Decimal),
    ("--repeat-penalty", Takes::Decimal),
    ("--reasoning-temp", Takes::Decimal),
    ("--pcie-frac", Takes::Decimal),
    ("--lora-scale", Takes::Decimal),
    ("--kv", Takes::Words(&["f16", "f32", "q8", "k8v4", "fp4"], false)),
    ("--kv-ring", Takes::Words(&["auto", "on", "off"], false)),
    ("--gpu", Takes::Words(&["auto", "off"], true)),
    ("--cpu-moe", Takes::Words(&["auto"], true)),
    ("--moe-prefetch", Takes::Words(&["on", "off", "auto"], false)),
    ("--yield-on-request", Takes::Words(&["on", "off"], false)),
    ("--reasoning-effort", Takes::Words(&["low", "high", "max"], false)),
    ("--think", Takes::Words(&["on", "off", "auto"], false)),
    ("--mlock", Takes::Switch),
    ("--no-mtp", Takes::Switch),
    ("--draft-required", Takes::Switch),
    ("--loop-guard", Takes::Switch),
    ("--ignore-eos", Takes::Switch),
    ("--no-bos", Takes::Switch),
    ("--force-uncertified", Takes::Switch),
    ("--draft", Takes::Private),
    ("--lora", Takes::Private),
    ("--adapter", Takes::Private),
    ("--chat-template", Takes::Private),
    ("--reserve", Takes::Private),
    ("--rope", Takes::Private),
    ("--gpu-route", Takes::Private),
    ("--record", Takes::Private),
    ("--reasoning-budget-message", Takes::Private),
];

fn is_number(w: &str, fraction: bool) -> bool {
    let digits = w.strip_prefix('-').unwrap_or(w);
    let (whole, part) = digits.split_once('.').unwrap_or((digits, ""));
    !whole.is_empty()
        && whole.len() <= 20
        && whole.bytes().all(|b| b.is_ascii_digit())
        && (part.is_empty() || fraction && part.len() <= 20 && part.bytes().all(|b| b.is_ascii_digit()))
        && (fraction || !digits.contains('.'))
}

fn safe(kind: Takes, value: &str) -> bool {
    match kind {
        Takes::Number => is_number(value, false),
        Takes::Decimal => is_number(value, true),
        Takes::Words(words, number) => words.contains(&value) || number && is_number(value, false),
        Takes::Switch | Takes::Private => false,
    }
}

fn known(name: &str) -> Option<Takes> {
    KNOWN.iter().find(|(n, _)| *n == name).map(|(_, k)| *k)
}

/// The words of `args=` as they may be shown. A name of one of Runner's options above is shown, and its value
/// when that is a number or one of its words. Every other word is `(private)`: an option Runner may have that is
/// not listed here, a path, free text, or a secret.
pub fn shown_args(args: &[String]) -> Vec<String> {
    let mut out = vec![];
    let mut words = args.iter().peekable();
    while let Some(w) = words.next() {
        let (name, inline) = match w.split_once('=') {
            Some((n, v)) if n.starts_with('-') => (n, Some(v)),
            _ => (w.as_str(), None),
        };
        let Some(kind) = known(name) else {
            out.push(PRIVATE.into());
            continue;
        };
        match (kind, inline) {
            (Takes::Switch, None) => out.push(name.into()),
            (_, Some(v)) => out.push(format!("{name}={}", if safe(kind, v) { v } else { PRIVATE })),
            (_, None) => {
                out.push(name.into());
                // The next word is its value, unless it is an option of its own. A negative number is a value.
                if let Some(next) = words.next_if(|n| !n.starts_with('-') || is_number(n, true)) {
                    out.push(if safe(kind, next) { next.clone() } else { PRIVATE.into() });
                }
            }
        }
    }
    out
}

/// The folder the override lies in.
fn folder(paths: &Paths) -> PathBuf {
    paths.local_folder()
}

/// The folder must be a folder of the user's own, not a link to one.
fn own_folder(dir: &Path) -> Result<(), String> {
    match dir.symlink_metadata() {
        Ok(m) if m.is_dir() && m.uid() == nix::unistd::geteuid().as_raw() => Ok(()),
        Ok(m) if m.file_type().is_symlink() => {
            Err("its folder is a link; Dojo reads the override only from a folder of the user's own".into())
        }
        Ok(_) => Err("its folder is not a folder of the user's own".into()),
        Err(_) => Err("its folder cannot be read".into()),
    }
}

/// The override as it is now. Without a folder, or with no file under the name, there is none.
pub fn read(paths: &Paths) -> Found {
    read_named(paths).0
}

/// The same, and the model file the text names when it names an absolute path, also when the override cannot
/// be served: the cache looks at that file too, so that one that comes back is seen.
fn read_named(paths: &Paths) -> (Found, Option<PathBuf>) {
    let dir = folder(paths);
    let path = dir.join("local");
    if dir.symlink_metadata().is_err() {
        return (Found::Absent, None);
    }
    if let Err(why) = own_folder(&dir) {
        // Through a linked folder only whether something is there is asked, so that a link with nothing in it
        // stops nothing.
        return (if path.symlink_metadata().is_ok() { Found::Invalid(why) } else { Found::Absent }, None);
    }
    let mut f = match open_own(&path, Open::Look) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return (Found::Absent, None),
        Err(_) => {
            return (Found::Invalid("it is a link, a second name of another file, not the user's own, or no regular file".into()), None);
        }
    };
    let mut text = vec![];
    if (&mut f).take(OVERRIDE_MAX + 1).read_to_end(&mut text).is_err() {
        return (Found::Invalid("it cannot be read".into()), None);
    }
    if text.len() as u64 > OVERRIDE_MAX {
        return (Found::Invalid(format!("it is longer than {} KiB", OVERRIDE_MAX >> 10)), None);
    }
    let (named, parsed) = parse_named(&text);
    let named = named.filter(|f| f.starts_with('/')).map(PathBuf::from);
    match parsed {
        Ok(o) => (Found::Active(o), named),
        Err(why) => (Found::Invalid(why), named),
    }
}

/// Read a local override. The model file must be a regular file and its path cannot contain an equals sign.
/// A refusal names the line and the problem without exposing its contents.
pub fn parse(text: &[u8]) -> Result<Override, String> {
    parse_named(text).1
}

/// The `file=` value as written, whatever comes of it, and what the text says.
fn parse_named(text: &[u8]) -> (Option<String>, Result<Override, String>) {
    let mut file = None::<String>;
    let parsed = parse_into(text, &mut file);
    (file, parsed)
}

fn parse_into(text: &[u8], named: &mut Option<String>) -> Result<Override, String> {
    let (mut file, mut args, mut env) = (None::<String>, String::new(), String::new());
    let mut keys = std::collections::BTreeSet::new();
    for (at, line) in text.split(|b| *b == b'\n').enumerate() {
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        let n = at + 1;
        if line.is_empty() || line.starts_with(b"#") {
            continue;
        }
        let line = std::str::from_utf8(line).map_err(|_| format!("line {n} is not text"))?;
        let Some((key, value)) = line.split_once('=') else { return Err(format!("line {n} is not key=value")) };
        if !keys.insert(key) {
            return Err(format!("line {n} repeats a key"));
        }
        match key {
            "file" => file = Some(value.into()),
            "args" => args = value.into(),
            "env" => env = value.into(),
            _ => return Err(format!("line {n} has a key other than file, args and env")),
        }
    }
    named.clone_from(&file);
    let file = file.filter(|f| !f.is_empty()).ok_or("it names no file (a line file=/path/to/model.gguf)")?;
    if !file.starts_with('/') {
        return Err("file= is not an absolute path (one that starts with /)".into());
    }
    if file.contains('=') {
        return Err("file= has a '=', which Runner reads as NAME=PATH. Rename the file or its folder".into());
    }
    match Path::new(&file).symlink_metadata() {
        Err(_) => return Err("file= names a file that is not there".into()),
        Ok(m) if m.file_type().is_symlink() => return Err("file= names a link. Name the model file itself".into()),
        Ok(m) if !m.is_file() => return Err("file= names something that is no regular file".into()),
        Ok(_) => {}
    }
    let words = |s: &str| s.split([' ', '\t']).filter(|w| !w.is_empty()).map(String::from).collect::<Vec<_>>();
    let args = words(&args);
    if let Some(ours) = args.iter().find_map(|w| OURS.iter().find(|o| w == *o || w.strip_prefix(*o).is_some_and(|r| r.starts_with('=')))) {
        return Err(format!("args= sets {ours}, which the supervisor sets itself"));
    }
    let mut pairs = vec![];
    for (at, pair) in words(&env).into_iter().enumerate() {
        let named = pair.split_once('=').filter(|(name, _)| {
            name.bytes().next().is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
                && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        });
        let Some((name, value)) = named else { return Err(format!("env= word {} is not NAME=VALUE", at + 1)) };
        pairs.push((name.to_string(), value.to_string()));
    }
    let digest = Sha256::digest(text).iter().map(|b| format!("{b:02x}")).collect();
    Ok(Override { file: file.into(), args, env: pairs, digest })
}

/// What a look at a path tells without opening it: enough to see that it changed.
pub type FileStamp = (u64, u64, u64, i64, i64, i64, i64, u32);
pub type Stamp = Option<FileStamp>;

pub(crate) fn file_stamp(m: std::fs::Metadata) -> FileStamp {
    (m.dev(), m.ino(), m.size(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec(), m.mode())
}

pub(crate) fn stamp(p: &Path) -> Stamp {
    p.symlink_metadata().ok().map(file_stamp)
}

/// The override as it was last read, for the places that look often: status, the watch, `restart_needed`. It is
/// read again only when the folder, `local`, `local.saved` or the model file its text names looks different, in
/// any state: one that was invalid for a missing model is seen when the model comes back. What was read while
/// one of them changed is not kept. A start does not use it: that reads the file as it is.
#[derive(Default)]
pub struct Cache(std::sync::Mutex<Option<Kept>>);

struct Kept {
    stamps: Vec<Stamp>,
    named: Option<PathBuf>,
    found: Found,
    saved: bool,
}

impl Cache {
    fn stamps(paths: &Paths, named: Option<&Path>) -> Vec<Stamp> {
        let dir = folder(paths);
        let mut all = vec![stamp(&dir), stamp(&dir.join("local")), stamp(&dir.join("local.saved"))];
        all.extend(named.map(stamp));
        all
    }

    /// What lies under `local`, and whether `local.saved` is there.
    pub fn get(&self, paths: &Paths) -> (Found, bool) {
        let mut kept = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(k) = kept.as_ref()
            && k.stamps == Self::stamps(paths, k.named.as_deref())
        {
            return (k.found.clone(), k.saved);
        }
        let before = Self::stamps(paths, None);
        let (found, named) = read_named(paths);
        let saved = folder(paths).join("local.saved").symlink_metadata().is_ok();
        let stamps = Self::stamps(paths, named.as_deref());
        // Kept only when nothing moved while it was read; otherwise the next look reads again.
        *kept = (stamps[..before.len()] == before[..]).then(|| Kept { stamps, named, found: found.clone(), saved });
        (found, saved)
    }

    /// The state alone: `active`, `invalid`, `saved` or `absent`.
    pub fn state(&self, paths: &Paths) -> &'static str {
        state_of(&self.get(paths))
    }

    pub fn status(&self, paths: &Paths) -> Value {
        status_of(paths, self.get(paths))
    }
}

fn state_of((found, saved): &(Found, bool)) -> &'static str {
    match found {
        Found::Active(_) => "active",
        Found::Invalid(_) => "invalid",
        Found::Absent if *saved => "saved",
        Found::Absent => "absent",
    }
}

/// What status says of it.
pub fn status(paths: &Paths) -> Value {
    let saved = folder(paths).join("local.saved").symlink_metadata().is_ok();
    status_of(paths, (read(paths), saved))
}

pub(crate) fn status_of(paths: &Paths, (found, saved): (Found, bool)) -> Value {
    let dir = folder(paths);
    let state = state_of(&(found.clone(), saved));
    let mut v = json!({"state": state, "path": dir.join("local").to_string_lossy(), "saved_present": saved, "file": null, "args": [], "env_names": [], "reason": null});
    match found {
        Found::Absent => {}
        Found::Invalid(why) => v["reason"] = json!(why),
        Found::Active(o) => {
            let shown = o.shown();
            for key in ["file", "args", "env_names"] {
                v[key] = shown[key].clone();
            }
        }
    }
    v
}

/// The error of a start of Primary while the override cannot be served.
pub fn invalid(paths: &Paths, why: &str) -> ApiError {
    let path = folder(paths).join("local");
    ApiError::new(
        Code::OverrideInvalid,
        format!("the local override in {} cannot be served: {why}. Nothing is served in its place", path.display()),
    )
    .with("path", path.to_string_lossy().into_owned())
    .with("reason", why)
}

/// `local` becomes `local.saved` (`on` false), or the other way round. Refused when the other name is taken, or
/// when what is there is not a regular file of the user's own. The rename itself does not replace: what is under
/// the other name, should it come between the look and the rename, stays.
pub fn toggle(paths: &Paths, on: bool) -> Result<Value, ApiError> {
    let dir = folder(paths);
    let (from, to) = if on { (dir.join("local.saved"), dir.join("local")) } else { (dir.join("local"), dir.join("local.saved")) };
    let name = |p: &Path| p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    own_folder(&dir).map_err(|why| ApiError::new(Code::NotFound, format!("{}: {why}", dir.display())))?;
    match from.symlink_metadata() {
        Err(_) => return Err(ApiError::new(Code::NotFound, format!("there is no {} to rename", from.display()))),
        Ok(m) if !m.is_file() || m.nlink() != 1 || m.uid() != nix::unistd::geteuid().as_raw() => {
            let why = format!("{} is a link, a second name of another file, not the user's own, or no regular file", name(&from));
            return Err(ApiError::new(Code::InvalidRequest, why));
        }
        Ok(_) => {}
    }
    let taken = || {
        let why = format!("{} is there already, and Dojo does not write over it. Move it away and try again", to.display());
        ApiError::new(Code::InvalidRequest, why).with("path", to.to_string_lossy().into_owned())
    };
    if to.symlink_metadata().is_ok() {
        return Err(taken());
    }
    use rustix::fs::{CWD, RenameFlags, renameat_with};
    match renameat_with(CWD, &from, CWD, &to, RenameFlags::NOREPLACE) {
        Ok(()) => Ok(status(paths)),
        Err(rustix::io::Errno::EXIST) => Err(taken()),
        Err(rustix::io::Errno::NOSYS | rustix::io::Errno::INVAL | rustix::io::Errno::NOTSUP) => {
            let why =
                format!("this file system cannot rename {} without the risk of writing over another file; nothing moved", name(&from));
            Err(ApiError::new(Code::Internal, why))
        }
        Err(e) => Err(ApiError::new(Code::Internal, format!("{} could not be renamed: {e}", from.display()))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model(dir: &Path) -> PathBuf {
        let m = dir.join("m.gguf");
        std::fs::write(&m, b"GGUF").unwrap();
        m
    }

    #[test]
    fn it_reads_the_legacy_override_format() {
        let dir = tempfile::tempdir().unwrap();
        let m = model(dir.path());
        let text = format!("# mine\n\nfile={}\nargs=-c 32768\t--kv q8  --mlock\nenv=RUNNER_A=1 _B=two=2\n", m.display());
        let o = parse(text.as_bytes()).unwrap();
        assert_eq!((o.file.as_path(), o.args.as_slice()), (m.as_path(), &["-c", "32768", "--kv", "q8", "--mlock"].map(String::from)[..]));
        assert_eq!(o.env, [("RUNNER_A".to_string(), "1".to_string()), ("_B".to_string(), "two=2".to_string())]);
        // Duplicate keys are ambiguous. A last line without a line feed still counts.
        assert!(parse(format!("args=-c 1\nfile={}\nargs=-c 2", m.display()).as_bytes()).is_err());
        let o = parse(format!("file={}\r\nargs=-c 2", m.display()).as_bytes()).unwrap();
        assert_eq!(o.args, ["-c", "2"]);
        assert_eq!(
            o.arguments(18200, 7)[..7],
            ["--serve", "--port", "18200", "--parent-pid", "7", "-m", m.to_str().unwrap()].map(OsString::from)
        );
        // Nothing is expanded.
        let o = parse(format!("file={}\nargs=$HOME `x` *", m.display()).as_bytes()).unwrap();
        assert_eq!(o.args, ["$HOME", "`x`", "*"]);
    }

    #[test]
    fn a_broken_override_is_refused_with_a_reason_that_holds_none_of_it() {
        let dir = tempfile::tempdir().unwrap();
        let m = model(dir.path());
        let link = dir.path().join("link.gguf");
        std::os::unix::fs::symlink(&m, &link).unwrap();
        let eq = dir.path().join("a=b.gguf");
        std::fs::write(&eq, b"").unwrap();
        let f = m.display();
        for (text, why) in [
            ("secret-line-without-equals".to_string(), "line 1 is not key=value"),
            (format!("file={f}\nsecret-key=v"), "line 2 has a key other than file, args and env"),
            ("args=-c 1".to_string(), "it names no file"),
            ("file=".to_string(), "it names no file"),
            ("file=relative/secret.gguf".to_string(), "file= is not an absolute path"),
            ("file=/no/such/secret.gguf".to_string(), "file= names a file that is not there"),
            (format!("file={}", link.display()), "file= names a link"),
            (format!("file={}", dir.path().display()), "file= names something that is no regular file"),
            (format!("file={}", eq.display()), "file= has a '='"),
            (format!("file={f}\nargs=-c 1 --port 9"), "args= sets --port, which the supervisor sets itself"),
            (format!("file={f}\nargs=--port=9"), "args= sets --port"),
            (format!("file={f}\nargs=--parent-pid 1"), "args= sets --parent-pid"),
            (format!("file={f}\nargs=-m x"), "args= sets -m"),
            (format!("file={f}\nargs=-hf o/m"), "args= sets -hf"),
            (format!("file={f}\nenv=OK=1 tok-secretvalue"), "env= word 2 is not NAME=VALUE"),
            (format!("file={f}\nenv=1A=secret"), "env= word 1 is not NAME=VALUE"),
            (format!("file={f}\nenv=A-B=secret"), "env= word 1 is not NAME=VALUE"),
            (format!("file={f}\nenv==secret"), "env= word 1 is not NAME=VALUE"),
        ] {
            let e = parse(text.as_bytes()).unwrap_err();
            assert!(e.starts_with(why), "{text:?}: {e}");
            assert!(!e.contains("secret") && !e.contains(&*f.to_string()), "{text:?}: {e}");
        }
        // A word that only starts like one of the supervisor's is the user's.
        assert!(parse(format!("file={f}\nargs=--portable -mlock").as_bytes()).is_ok());
        let not_text = [b"file=/x\xff".as_slice()].concat();
        assert_eq!(parse(&not_text).unwrap_err(), "line 1 is not text");
        // A comment that is not text is skipped, as the shell skips it.
        assert!(parse(&[b"#\xff\nfile=".as_slice(), f.to_string().as_bytes()].concat()).is_ok());
    }

    #[test]
    fn only_runners_option_names_and_their_number_or_word_values_are_shown() {
        let words = |s: &str| s.split(' ').map(String::from).collect::<Vec<_>>();
        assert_eq!(
            shown_args(&words("-c 32768 --kv q8 --gpu 20 --cpu-moe auto --temp 0.7 --mlock --top-k -1")),
            words("-c 32768 --kv q8 --gpu 20 --cpu-moe auto --temp 0.7 --mlock --top-k -1")
        );
        assert_eq!(shown_args(&words("--context=8192 --kv=q8")), words("--context=8192 --kv=q8"));
        for (asked, shown) in [
            ("--api-key sk-secret", "(private) (private)"),
            ("--api-key=sk-secret", "(private)"),
            ("--kv secret", "--kv (private)"),
            ("--kv=secret", "--kv=(private)"),
            ("-c secret", "-c (private)"),
            ("--draft /home/me/secret.gguf", "--draft (private)"),
            ("--chat-template=secret", "--chat-template=(private)"),
            ("secret", "(private)"),
            ("--mlock secret", "--mlock (private)"),
            ("--gpu 1.5", "--gpu (private)"),
        ] {
            assert_eq!(shown_args(&words(asked)), words(shown), "{asked}");
        }
    }

    fn home() -> (tempfile::TempDir, Paths) {
        let dir = tempfile::tempdir().unwrap();
        let paths = Paths { runner: dir.path().join(".dojo/runner-control"), run: dir.path().join(".dojo/run") };
        std::fs::create_dir_all(paths.local_folder()).unwrap();
        (dir, paths)
    }

    #[test]
    fn status_shows_the_file_option_names_and_variable_names_only() {
        let (dir, paths) = home();
        assert_eq!(status(&paths)["state"], "absent");
        let m = model(dir.path());
        let local = paths.local_folder().join("local");
        std::fs::write(&local, format!("file={}\nargs=-c 8192 --api-key sk-secret\nenv=TOKEN=tok-secretvalue\n", m.display())).unwrap();
        let s = status(&paths);
        assert_eq!((&s["state"], &s["file"], &s["env_names"]), (&json!("active"), &json!(m), &json!(["TOKEN"])), "{s}");
        assert_eq!(s["args"], json!(["-c", "8192", "(private)", "(private)"]));
        assert!(!s.to_string().contains("secret"), "{s}");
        std::fs::write(&local, "file=/no/secret/model.gguf\n").unwrap();
        let s = status(&paths);
        assert_eq!((&s["state"], &s["reason"]), (&json!("invalid"), &json!("file= names a file that is not there")), "{s}");
        assert!(!s.to_string().contains("secret"), "{s}");
        let a = invalid(&paths, s["reason"].as_str().unwrap());
        assert_eq!(a.code, Code::OverrideInvalid);
        assert!(!format!("{a:?}").contains("secret"));
    }

    #[test]
    fn a_link_a_second_name_or_a_linked_folder_is_not_read_through() {
        let (dir, paths) = home();
        let m = model(dir.path());
        let real = dir.path().join("real-local");
        std::fs::write(&real, format!("file={}\n", m.display())).unwrap();
        let local = paths.local_folder().join("local");
        std::os::unix::fs::symlink(&real, &local).unwrap();
        assert!(matches!(read(&paths), Found::Invalid(_)), "a link");
        std::fs::remove_file(&local).unwrap();
        std::fs::hard_link(&real, &local).unwrap();
        assert!(matches!(read(&paths), Found::Invalid(_)), "a second name");
        std::fs::remove_file(&local).unwrap();
        // A linked folder: invalid when an override lies behind it, nothing when none does.
        let elsewhere = dir.path().join("elsewhere");
        std::fs::create_dir(&elsewhere).unwrap();
        std::fs::remove_dir(paths.local_folder()).unwrap();
        std::os::unix::fs::symlink(&elsewhere, paths.local_folder()).unwrap();
        assert_eq!(read(&paths), Found::Absent);
        std::fs::write(elsewhere.join("local"), format!("file={}\n", m.display())).unwrap();
        let Found::Invalid(why) = read(&paths) else { panic!() };
        assert!(why.contains("its folder is a link"), "{why}");
        // Too long.
        std::fs::remove_file(paths.local_folder()).unwrap();
        std::fs::create_dir(paths.local_folder()).unwrap();
        std::fs::write(&local, vec![b'#'; (OVERRIDE_MAX + 1) as usize]).unwrap();
        assert_eq!(read(&paths), Found::Invalid("it is longer than 64 KiB".into()));
    }

    #[test]
    fn the_cache_reads_again_only_when_something_looks_different() {
        let (dir, paths) = home();
        let m = model(dir.path());
        let cache = Cache::default();
        assert_eq!(cache.state(&paths), "absent");
        let local = paths.local_folder().join("local");
        std::fs::write(&local, format!("file={}\n", m.display())).unwrap();
        assert_eq!(cache.state(&paths), "active");
        // Another text of the same length is another file to a look: its time or its size changes.
        std::fs::write(&local, "file=/no/such/model.gguf\n").unwrap();
        assert_eq!(cache.state(&paths), "invalid");
        std::fs::write(&local, format!("file={}\n", m.display())).unwrap();
        assert_eq!(cache.state(&paths), "active");
        // The model file it names goes away.
        std::fs::remove_file(&m).unwrap();
        assert_eq!(cache.state(&paths), "invalid");
        model(dir.path());
        assert_eq!(cache.state(&paths), "active");
        toggle(&paths, false).unwrap();
        assert_eq!(cache.state(&paths), "saved");
        assert_eq!(cache.status(&paths)["state"], "saved");
    }

    #[test]
    fn a_toggle_renames_and_never_writes_over_a_file() {
        let (dir, paths) = home();
        let m = model(dir.path());
        let (local, saved) = (paths.local_folder().join("local"), paths.local_folder().join("local.saved"));
        std::fs::write(&local, format!("file={}\n", m.display())).unwrap();
        assert_eq!(toggle(&paths, false).unwrap()["state"], "saved");
        assert!(!local.exists() && saved.exists());
        assert_eq!(toggle(&paths, false).unwrap_err().code, Code::NotFound);
        assert_eq!(toggle(&paths, true).unwrap()["state"], "active");
        // The other name taken: nothing moves, and neither file changes.
        std::fs::write(&saved, b"the user's own older one").unwrap();
        let e = toggle(&paths, false).unwrap_err();
        assert!(e.code == Code::InvalidRequest && e.message.contains("does not write over it"), "{e:?}");
        assert_eq!(std::fs::read(&saved).unwrap(), b"the user's own older one");
        assert!(std::fs::read_to_string(&local).unwrap().starts_with("file="));
        assert!(toggle(&paths, true).is_err());
        // A link under the name is not renamed.
        std::fs::remove_file(&saved).unwrap();
        std::fs::remove_file(&local).unwrap();
        std::os::unix::fs::symlink(&m, &local).unwrap();
        assert_eq!(toggle(&paths, false).unwrap_err().code, Code::InvalidRequest);
        assert!(local.symlink_metadata().is_ok() && saved.symlink_metadata().is_err());
    }
}
