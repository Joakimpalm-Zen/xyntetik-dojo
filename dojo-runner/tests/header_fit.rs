//! A fit before a download (`fit.check` with `model`), and the pull that follows one
//! (`model.pull`), against a stand-in for the Hub on this machine and the stand-in Runner. Nothing
//! here reaches the real Hub, a real cache or a real model: a pull writes into a cache of the test's own.
mod common;
use common::*;
use dojo_runner::contract::{Code, Kind, Operation, Phase, StartedBy};
use dojo_runner::fit::Ask;
use dojo_runner::hub::Hub;
use dojo_runner::supervisor::Supervisor;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const MIB: u64 = 1 << 20;
const REV: &str = "0123456789abcdef0123456789abcdef01234567";

/// A file the stand-in Hub serves without holding it: a header that says its own length (what the stand-in
/// Runner reads), then a pattern.
#[derive(Clone, Copy)]
struct Blob {
    len: u64,
    header: u64,
    broken: bool,
}

fn blob(len: u64, header: u64) -> Blob {
    Blob { len, header, broken: false }
}

impl Blob {
    /// Bytes `from..to` of it.
    fn bytes(&self, from: u64, to: u64) -> Vec<u8> {
        let mut out: Vec<u8> = (from..to).map(|i| (i % 251) as u8).collect();
        let mut first = b"TESTGGUF".to_vec();
        first.extend(self.header.to_le_bytes());
        first.push(if self.broken { b'B' } else { b'.' });
        for i in from..to.min(first.len() as u64) {
            out[(i - from) as usize] = first[i as usize];
        }
        out
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Way {
    Ranged,
    /// Sends the whole file from its start, without a length.
    IgnoresRange,
    /// Answers 206 with another range than the one asked for.
    WrongRange,
    /// Sends a little, and then nothing.
    Stalls,
}

/// One request as the stand-in saw it: its path, its range and its authorization.
#[derive(Clone, Debug)]
struct Seen {
    path: String,
    range: Option<String>,
    auth: Option<String>,
}

struct State {
    sha: String,
    files: Vec<(String, Option<u64>, Option<Blob>)>,
    way: Way,
    list_status: Option<u16>,
    /// Where a file redirects to. `{path}` stands for the path that was asked.
    redirect: Option<String>,
    seen: Vec<Seen>,
    /// The digest the list gives of a file, as the Hub gives it of a file in LFS.
    digests: std::collections::BTreeMap<String, String>,
}

#[derive(Clone)]
struct StandIn {
    base: String,
    state: Arc<Mutex<State>>,
}

impl StandIn {
    fn new() -> Self {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", l.local_addr().unwrap());
        let state = Arc::new(Mutex::new(State {
            sha: REV.into(),
            files: vec![],
            way: Way::Ranged,
            list_status: None,
            redirect: None,
            seen: vec![],
            digests: Default::default(),
        }));
        let s = state.clone();
        std::thread::spawn(move || {
            for c in l.incoming().flatten() {
                let s = s.clone();
                std::thread::spawn(move || serve(c, &s));
            }
        });
        Self { base, state }
    }
    fn put(&self, name: &str, b: Blob) {
        self.state.lock().unwrap().files.push((name.into(), Some(b.len), Some(b)));
    }
    /// A name in the list, and nothing behind it.
    fn list_only(&self, name: &str) {
        self.state.lock().unwrap().files.push((name.into(), Some(1), None));
    }
    fn way(&self, w: Way) {
        self.state.lock().unwrap().way = w;
    }
    fn hub(&self) -> Hub {
        Hub { base: self.base.clone() }
    }
    fn seen(&self) -> Vec<Seen> {
        self.state.lock().unwrap().seen.clone()
    }
    /// The ranges asked of files, in order.
    fn ranges(&self) -> Vec<String> {
        self.seen().into_iter().filter(|s| s.path.contains("/resolve/")).map(|s| s.range.unwrap_or_default()).collect()
    }
}

fn decode(s: &str) -> String {
    let b = s.as_bytes();
    let (mut out, mut i) = (vec![], 0);
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() + 1 {
            out.push(u8::from_str_radix(&s[i + 1..i + 3], 16).unwrap());
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap()
}

fn send(c: &mut TcpStream, b: Blob, from: u64, to: u64) {
    let mut at = from;
    while at < to {
        let n = (to - at).min(256 << 10);
        if c.write_all(&b.bytes(at, at + n)).is_err() {
            return;
        }
        at += n;
    }
}

fn serve(mut c: TcpStream, state: &Mutex<State>) {
    let mut lines = BufReader::new(c.try_clone().unwrap()).lines();
    let Some(Ok(first)) = lines.next() else { return };
    let path = first.split(' ').nth(1).unwrap_or("").to_string();
    let (mut range, mut auth) = (None, None);
    for l in lines.map_while(Result::ok).take_while(|l| !l.is_empty()) {
        if let Some((k, v)) = l.split_once(':') {
            match k.to_ascii_lowercase().as_str() {
                "range" => range = Some(v.trim().to_string()),
                "authorization" => auth = Some(v.trim().to_string()),
                _ => {}
            }
        }
    }
    let empty = |c: &mut TcpStream, status: &str, more: &str| {
        let _ = write!(c, "HTTP/1.1 {status}\r\n{more}Content-Length: 0\r\nConnection: close\r\n\r\n");
    };
    let mut st = state.lock().unwrap();
    st.seen.push(Seen { path: path.clone(), range: range.clone(), auth });
    if path.starts_with("/api/models/") && path.ends_with("?blobs=true") {
        if let Some(code) = st.list_status {
            return empty(&mut c, &format!("{code} No"), "");
        }
        let siblings: Vec<Value> = st
            .files
            .iter()
            .map(|(n, size, _)| match st.digests.get(n) {
                Some(d) => json!({"rfilename": n, "size": size, "lfs": {"sha256": d, "size": size}}),
                None => json!({"rfilename": n, "size": size}),
            })
            .collect();
        let body = json!({"sha": st.sha, "siblings": siblings}).to_string();
        let _ = write!(c, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        return;
    }
    let Some((_, file)) = path.split_once(&format!("/resolve/{}/", st.sha)) else { return empty(&mut c, "404 Not Found", "") };
    if let Some(to) = &st.redirect {
        return empty(&mut c, "302 Found", &format!("Location: {}\r\n", to.replace("{path}", &path)));
    }
    let name = decode(file);
    let Some(b) = st.files.iter().find(|(n, ..)| *n == name).and_then(|(.., b)| *b) else { return empty(&mut c, "404 Not Found", "") };
    let way = st.way;
    drop(st);
    let asked = range.as_deref().and_then(|r| r.strip_prefix("bytes=")).and_then(|r| r.split_once('-'));
    let (a, z) = asked.map(|(a, z)| (a.parse::<u64>().unwrap(), z.parse::<u64>().unwrap())).unwrap_or((0, b.len - 1));
    match way {
        Way::IgnoresRange => {
            let _ = write!(c, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n");
            send(&mut c, b, 0, b.len);
        }
        _ if a >= b.len => empty(&mut c, "416 Range Not Satisfiable", &format!("Content-Range: bytes */{}\r\n", b.len)),
        _ => {
            let z = z.min(b.len - 1);
            let shown = if way == Way::WrongRange { a + 1 } else { a };
            let head = format!("Content-Range: bytes {shown}-{z}/{}\r\nContent-Length: {}\r\nConnection: close", b.len, z - a + 1);
            let _ = write!(c, "HTTP/1.1 206 Partial Content\r\n{head}\r\n\r\n");
            if way == Way::Stalls {
                send(&mut c, b, a, a + 1000);
                std::thread::sleep(Duration::from_secs(30));
                return;
            }
            send(&mut c, b, a, z + 1);
        }
    }
}

struct Ends(Arc<Supervisor>);

impl Drop for Ends {
    fn drop(&mut self) {
        let _ = self.0.shutdown(true);
        self.0.end();
    }
}

/// A supervisor that asks `hub`, with `extra` in its environment.
fn supervisor(h: &Home, hub: Hub, extra: &[(&str, &str)]) -> (Arc<Supervisor>, Ends) {
    guard::clear(h.dir.path());
    let mut outside = h.outside();
    outside.hub = hub;
    for (k, v) in extra {
        outside.around.insert(k.into(), v.into());
    }
    let s = Supervisor::new(h.paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), outside);
    (s.clone(), Ends(s))
}

fn ask(params: Value) -> Ask {
    serde_json::from_value(params).unwrap()
}

/// What the question's folders left: nothing, once it has ended.
fn left(h: &Home) -> Vec<String> {
    std::fs::read_dir(h.paths.fit()).into_iter().flatten().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect()
}

fn missing(v: &Value) -> (&str, Option<u64>) {
    (v["missing"][0]["code"].as_str().unwrap_or("-"), v["missing"][0]["part"].as_u64())
}

/// 7.2: a header of 12 MiB, of 20 MiB and of 200 MiB gives one fetch, two fetches and `header_too_large`.
#[test]
fn a_header_is_fetched_in_growing_steps_and_one_too_large_is_given_up() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.put("M-H12.gguf", blob(40 * MIB, 12 * MIB));
    hub.put("M-H20.gguf", blob(40 * MIB, 20 * MIB));
    hub.put("M-H200.gguf", blob(300 * MIB, 200 * MIB));
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);

    let small = s.fit_model(&ask(json!({"model": "o/m:H12"})), &|| false).unwrap();
    assert_eq!((small["answer"].as_str(), small["source"].as_str()), (Some("fits"), Some("header")), "{small}");
    assert_eq!(small["header_bytes"], json!(16 * MIB));
    assert_eq!(small.get("free_disk_bytes"), Some(&Value::Null));
    assert_eq!(hub.ranges(), ["bytes=0-16777215"]);
    assert_eq!(small["question"]["revision"], json!(REV));
    assert_eq!(small["question"]["files"], json!(["M-H12.gguf"]));
    // Nothing of it is in Runner's cache, which says no size of its disk here.
    assert_eq!((&small["download_bytes"], &small["disk_short"]), (&json!(40 * MIB), &Value::Null));
    assert!(left(&h).is_empty(), "{:?}", left(&h));

    let middle = s.fit_model(&ask(json!({"model": "o/m:H20"})), &|| false).unwrap();
    assert_eq!((middle["answer"].as_str(), &middle["header_bytes"]), (Some("fits"), &json!(32 * MIB)), "{middle}");
    // What was fetched is kept, and only what follows it is asked for.
    assert_eq!(hub.ranges()[1..], ["bytes=0-16777215", "bytes=16777216-33554431"]);

    let large = s.fit_model(&ask(json!({"model": "o/m:H200"})), &|| false).unwrap();
    assert_eq!((large["answer"].as_str(), missing(&large)), (Some("incomplete"), ("header_too_large", None)), "{large}");
    assert_eq!(hub.ranges()[3..], ["bytes=0-16777215", "bytes=16777216-33554431", "bytes=33554432-67108863", "bytes=67108864-134217727"]);
    assert!(large["missing"][0]["message"].as_str().unwrap().contains("128 MiB"), "{large}");
    assert!(left(&h).is_empty(), "{:?}", left(&h));
}

/// 7.3: a split model of three small parts: whole, with a part missing in the list, and with a part that
/// fails to load. The parts lie in a folder of the repository.
#[test]
fn a_split_model_is_read_whole_or_said_to_lack_a_part() {
    let h = Home::new();
    let hub = StandIn::new();
    for i in 1..=3 {
        hub.put(&format!("Q4/M-Q4-0000{i}-of-00003.gguf"), blob(2 * MIB, 64 << 10));
    }
    hub.put("Q8/M-Q8-00001-of-00003.gguf", blob(2 * MIB, 64 << 10));
    hub.put("Q8/M-Q8-00003-of-00003.gguf", blob(2 * MIB, 64 << 10));
    hub.put("B/M-B-00001-of-00002.gguf", blob(2 * MIB, 64 << 10));
    hub.put("B/M-B-00002-of-00002.gguf", Blob { broken: true, ..blob(2 * MIB, 64 << 10) });
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);

    let whole = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    assert_eq!((whole["answer"].as_str(), &whole["header_bytes"]), (Some("fits"), &json!(6 * MIB)), "{whole}");
    assert_eq!(whole["fit"]["model"]["split_parts"], json!(3));
    let first = whole["fit"]["path"].as_str().unwrap();
    assert!(first.starts_with(h.paths.fit().to_str().unwrap()) && first.ends_with("/M-Q4-00001-of-00003.gguf"), "{first}");
    assert_eq!(hub.ranges().len(), 3, "each part asked once: {:?}", hub.ranges());

    let lacking = s.fit_model(&ask(json!({"model": "o/m:Q8"})), &|| false).unwrap();
    assert_eq!(missing(&lacking), ("missing_part", Some(2)), "{lacking}");
    assert_eq!(hub.ranges().len(), 3, "nothing of a model that lacks a part is fetched");

    let broken = s.fit_model(&ask(json!({"model": "o/m:B"})), &|| false).unwrap();
    // Both parts are whole, so `unreadable` is about the file, and not about what was fetched of it.
    assert_eq!(
        (broken["answer"].as_str(), broken["fit"]["refusal"]["code"].as_str()),
        (Some("will_not_load"), Some("unreadable")),
        "{broken}"
    );
    assert!(broken["fit"]["refusal"]["message"].as_str().unwrap().contains("M-B-00002-of-00002.gguf"));
    assert!(left(&h).is_empty(), "{:?}", left(&h));
}

/// 7.4: a server that ignores ranges is read no further than asked, even without a length. One that answers
/// with another range than the one asked for is refused.
#[test]
fn what_a_server_sends_beyond_the_asked_size_is_not_taken() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.put("M-A.gguf", blob(100 * MIB, MIB));
    hub.put("M-B.gguf", blob(100 * MIB, 20 * MIB));
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);

    hub.way(Way::IgnoresRange);
    let one = s.fit_model(&ask(json!({"model": "o/m:A"})), &|| false).unwrap();
    assert_eq!((one["answer"].as_str(), &one["header_bytes"]), (Some("fits"), &json!(16 * MIB)), "{one}");
    // The second step begins the file again, and stops at its own size.
    let two = s.fit_model(&ask(json!({"model": "o/m:B"})), &|| false).unwrap();
    assert_eq!((two["answer"].as_str(), &two["header_bytes"]), (Some("fits"), &json!(32 * MIB)), "{two}");

    hub.way(Way::WrongRange);
    let e = s.fit_model(&ask(json!({"model": "o/m:A"})), &|| false).unwrap_err();
    assert_eq!(e.code, Code::DownloadFailed, "{e:?}");
    assert!(e.message.contains("bytes 0-16777215 were asked for and bytes 1-16777215 came"), "{e:?}");
    assert!(left(&h).is_empty(), "{:?}", left(&h));
}

/// 7.4: `HF_TOKEN` goes to the Hub, and not to where it redirects.
#[test]
fn the_token_goes_to_the_hub_and_not_where_it_redirects() {
    let h = Home::new();
    let (hub, elsewhere) = (StandIn::new(), StandIn::new());
    hub.put("M.gguf", blob(4 * MIB, MIB));
    elsewhere.put("M.gguf", blob(4 * MIB, MIB));
    hub.state.lock().unwrap().redirect = Some(format!("{}{{path}}", elsewhere.base));
    let (s, _ends) = supervisor(&h, hub.hub(), &[("HF_TOKEN", "stand-in-token")]);

    let v = s.fit_model(&ask(json!({"model": "o/m"})), &|| false).unwrap();
    assert_eq!(v["answer"].as_str(), Some("fits"), "{v}");
    let at_hub = hub.seen();
    assert_eq!(at_hub.len(), 2, "{at_hub:?}");
    assert!(at_hub.iter().all(|s| s.auth.as_deref() == Some("Bearer stand-in-token")), "{at_hub:?}");
    let there = elsewhere.seen();
    assert_eq!(there.len(), 1, "{there:?}");
    assert!(there[0].auth.is_none() && there[0].range.as_deref() == Some("bytes=0-4194303"), "{there:?}");
    // The token is in no answer.
    assert!(!v.to_string().contains("stand-in-token"));
}

/// Where a redirect leads is shown by its origin alone: no signed query, also with no `/` after the host, and
/// no user. A redirect with a user in it is not followed. Neither the answer nor the log holds them.
#[test]
fn a_redirects_signature_and_user_are_shown_nowhere() {
    for (to, shown) in [
        // Nobody listens there, so the request fails on its way, where the library's text would name it.
        ("http://127.0.0.1:9?X-Sig=secret".to_string(), "http://127.0.0.1:9: it refused the connection"),
        ("http://127.0.0.1:9#secret".into(), "http://127.0.0.1:9: it refused the connection"),
        // A user with a password, put together here so that the source holds no address with one.
        (format!("http://user{}secret@127.0.0.1:9/x?X-Sig=secret", ':'), "it redirects to an address this program does not follow"),
    ] {
        let h = Home::new();
        let hub = StandIn::new();
        hub.put("M.gguf", blob(MIB, 4096));
        hub.state.lock().unwrap().redirect = Some(to.clone());
        let (s, _ends) = supervisor(&h, hub.hub(), &[("HF_TOKEN", "stand-in-token")]);
        let v = s.fit_model(&ask(json!({"model": "o/m"})), &|| false).unwrap();
        assert_eq!(missing(&v).0, "no_network", "{to}: {v}");
        let message = v["missing"][0]["message"].as_str().unwrap();
        assert!(message.ends_with(shown), "{to}: {message}");
        for secret in ["secret", "user", "stand-in-token"] {
            assert!(!v.to_string().contains(secret), "{to}: {secret} in {v}");
        }
        let log = std::fs::read_to_string(h.paths.logs().join("events.jsonl")).unwrap_or_default();
        assert!(!log.contains("secret") && !log.contains("stand-in-token"), "{to}: {log}");
    }
}

/// 7.4: a file name with `../` or an absolute path is refused, and nothing of its repository is fetched. A
/// name that is safe but not plain is not kept here either.
#[test]
fn a_file_name_that_could_lead_elsewhere_fetches_nothing() {
    for (listed, said) in [("../escape.gguf", "../escape.gguf"), ("/abs/M2.gguf", "/abs/M2.gguf"), ("x/M q.gguf", "plain names")] {
        let h = Home::new();
        let hub = StandIn::new();
        if listed.contains(' ') {
            hub.put(listed, blob(MIB, 4096));
        } else {
            hub.put("M.gguf", blob(MIB, 4096));
            hub.list_only(listed);
        }
        let (s, _ends) = supervisor(&h, hub.hub(), &[]);
        let v = s.fit_model(&ask(json!({"model": "o/m"})), &|| false).unwrap();
        assert_eq!(missing(&v), ("not_found", None), "{listed}: {v}");
        assert!(v["missing"][0]["message"].as_str().unwrap().contains(said), "{listed}: {v}");
        assert!(hub.ranges().is_empty(), "{listed}");
        assert!(left(&h).is_empty(), "{listed}: {:?}", left(&h));
    }
}

#[test]
fn an_incomplete_catalogue_preview_matches_the_desktop_fixture() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.state.lock().unwrap().list_status = Some(403);
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);
    let mut result = s.fit_model(&ask(json!({"model":"o/m","preview":{"context":"auto"}})), &|| false).unwrap();
    result["checked_at"] = json!("2026-12-19T10:00:00Z");
    let expected: Value = serde_json::from_str(include_str!("contract/preview-incomplete.json")).unwrap();
    assert_eq!(result, expected);
}

/// What the Hub refuses, and a Hub that is not there: `access_denied` names `HF_TOKEN`, `not_found` and
/// `no_network`. None of them is an error, and the question can be asked again.
#[test]
fn what_the_hub_refuses_is_said_in_the_contracts_words() {
    let h = Home::new();
    let hub = StandIn::new();
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);
    for (status, code) in [(401, "access_denied"), (403, "access_denied"), (404, "not_found"), (500, "no_network")] {
        hub.state.lock().unwrap().list_status = Some(status);
        let v = s.fit_model(&ask(json!({"model": "o/m"})), &|| false).unwrap();
        assert_eq!((v["answer"].as_str(), missing(&v).0), (Some("incomplete"), code), "{status}: {v}");
        assert_eq!(v["question"]["revision"], Value::Null);
        if code == "access_denied" {
            assert!(v["missing"][0]["message"].as_str().unwrap().contains("HF_TOKEN"), "{v}");
        }
    }
    let away = Home::new();
    let (nobody, _ends) = supervisor(&away, Hub { base: "http://127.0.0.1:9".into() }, &[]);
    let v = nobody.fit_model(&ask(json!({"model": "o/m"})), &|| false).unwrap();
    assert_eq!(missing(&v).0, "no_network", "{v}");
}

/// The settings become the flags a start with the same settings gives Runner, and what a start cannot do yet
/// is refused in the profile's words before anybody is asked anything.
#[test]
fn settings_are_a_profiles_and_what_a_start_cannot_do_is_refused() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.put("M.gguf", blob(MIB, 4096));
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);

    let v = s.fit_model(&ask(json!({"model": "o/m", "context": 8192, "kv": "q8", "slots": 2, "gpu": 20})), &|| false).unwrap();
    let args: Vec<&str> = v["fit"]["args"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
    assert_eq!(args[..4], ["--info", "fit", "--format", "json"]);
    assert_eq!(args[6..], ["-c", "8192", "--kv", "q8", "--parallel", "2", "--gpu", "20"], "{args:?}");
    assert_eq!(v["question"]["slots"], json!(2));
    let off = s.fit_model(&ask(json!({"model": "o/m", "gpu": "off", "kv": "auto", "slots": 1})), &|| false).unwrap();
    let args: Vec<&str> = off["fit"]["args"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
    assert_eq!(args[6..], ["--gpu", "off"], "{args:?}");
    // Their defaults ask for nothing.
    let plain = s.fit_model(&ask(json!({"model": "o/m", "cpu_moe": null, "inkling2_cuda": false})), &|| false).unwrap();
    assert_eq!(plain["fit"]["args"].as_array().unwrap().len(), 6, "{plain}");
    // The expert banks and Inkling 2's CUDA switch: words and a variable, as a start has them.
    let moe = s.fit_model(&ask(json!({"model": "o/m", "cpu_moe": "auto", "inkling2_cuda": true})), &|| false).unwrap();
    let args: Vec<&str> = moe["fit"]["args"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
    assert_eq!(args[6..], ["--cpu-moe", "auto"], "{args:?}");
    assert_eq!(moe["fit"]["inkling2_cuda"], json!("1"), "the fit runs in the start's environment");
    assert_eq!(plain["fit"]["inkling2_cuda"], Value::Null);
    let asked = hub.seen().len();

    for (params, field) in [
        (json!({"model": "o/m", "context": "auto"}), "context"),
        (json!({"model": "o/m", "context": "long"}), "context"),
        (json!({"model": "o/m", "cpu_moe": true}), "cpu_moe"),
        (json!({"model": "o/m", "inkling2_cuda": "yes"}), "inkling2_cuda"),
        (json!({"model": "o/m", "cpu_moe": 0}), "cpu_moe"),
        (json!({"model": "o/m", "kv": "q2"}), "kv"),
        (json!({"model": "o/m", "slots": 0}), "slots"),
        (json!({"model": "o/m", "gpu": "half"}), "gpu"),
        (json!({"model": "o/../m"}), "model"),
        (json!({"model": "o/m:-x"}), "model"),
    ] {
        let e = s.fit_model(&ask(params.clone()), &|| false).unwrap_err();
        assert_eq!((e.code, e.details.get("field").and_then(Value::as_str)), (Code::InvalidRequest, Some(field)), "{params}: {e:?}");
        assert!(!e.message.starts_with("server."), "{e:?}");
    }
    assert_eq!(hub.seen().len(), asked, "a refused question asks nothing of the Hub");
}

fn request(stream: &mut UnixStream, mut line: Value) {
    line["schema"] = json!(dojo_runner::contract::SCHEMA);
    stream.write_all(format!("{line}\n").as_bytes()).unwrap();
}

fn answer(stream: &mut UnixStream) -> Value {
    let mut line = String::new();
    BufReader::new(stream.try_clone().unwrap()).read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

/// On the socket: a model question and a profile question, never both; unknown settings are refused; and a
/// question whose client goes away is ended, with its folder.
#[test]
fn on_the_socket_a_question_is_one_or_the_other_and_ends_with_its_client() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.put("M.gguf", blob(64 * MIB, 20 * MIB));
    guard::clear(h.dir.path());
    let mut outside = h.outside();
    outside.hub = hub.hub();
    let only = dojo_runner::server::only_one(&h.paths).unwrap().expect("free lock");
    let s = Supervisor::new(h.paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), outside);
    let _ends = Ends(s.clone());
    let (bg, paths) = (s.clone(), h.paths.clone());
    std::thread::spawn(move || {
        let _ = dojo_runner::server::serve(bg, &paths, only);
    });
    until("socket answers", Duration::from_secs(5), || dojo_runner::client::Client::find(&h.paths).ok().flatten().is_some());
    let mut client = dojo_runner::client::Client::find(&h.paths).unwrap().unwrap();

    for (params, why) in [
        (json!({"model": "o/m", "temperature": 0.2}), "temperature"),
        (json!({"profile_id": "p", "kv": "q8"}), "kv"),
        (json!({"profile_id": "p", "model": "o/m"}), "model"),
        (json!({}), "model"),
    ] {
        let e = client.ask("fit.check", params.clone()).unwrap().unwrap_err();
        assert!(e.code == Code::InvalidRequest && e.message.contains(why), "{params}: {e:?}");
    }
    // A pull is never asked for without the revision its fit read, and takes nothing it does not know.
    for (params, why) in [
        (json!({"model": "o/m"}), "revision"),
        (json!({"model": "o/m", "revision": REV, "context": 4096}), "context"),
        (json!({"revision": REV}), "model"),
    ] {
        let e = client.ask("model.pull", params.clone()).unwrap().unwrap_err();
        assert!(e.code == Code::InvalidRequest && e.message.contains(why), "{params}: {e:?}");
    }
    assert!(hub.seen().is_empty());
    let whole = client.ask("fit.check", json!({"model": "o/m"})).unwrap().unwrap();
    assert_eq!((whole["answer"].as_str(), &whole["header_bytes"]), (Some("fits"), &json!(32 * MIB)), "{whole}");

    // The next one is cut off in the middle of a range.
    hub.way(Way::Stalls);
    let mut raw = UnixStream::connect(h.paths.socket()).unwrap();
    request(&mut raw, json!({"id": "q", "op": "fit.check", "params": {"model": "o/m"}}));
    until("a range is asked for", Duration::from_secs(10), || hub.ranges().len() == 3);
    assert_eq!(left(&h).len(), 1, "{:?}", left(&h));
    drop(raw);
    until("its folder is gone", Duration::from_secs(5), || left(&h).is_empty());

    // A client that stays gets its answer.
    hub.way(Way::Ranged);
    let mut stays = UnixStream::connect(h.paths.socket()).unwrap();
    request(&mut stays, json!({"id": "r", "op": "fit.check", "params": {"model": "o/m", "context": 4096}}));
    let got = answer(&mut stays);
    assert_eq!((got["id"].as_str(), got["result"]["answer"].as_str()), (Some("r"), Some("fits")), "{got}");
}

/// What questions that were cut off left, as when the supervisor was killed, is gone at the next start. A
/// stranger's file, a folder by another name and a link with this program's kind of name stay.
#[test]
fn what_a_killed_supervisor_left_is_gone_at_the_next_start_and_nothing_else() {
    let h = Home::new();
    let all = h.paths.fit();
    let ours = all.join("fit-0123456789abcdef");
    std::fs::create_dir_all(&ours).unwrap();
    std::fs::write(ours.join("M-00001-of-00002.gguf"), b"TESTGGUF").unwrap();
    std::fs::write(all.join("notes.txt"), b"somebody's").unwrap();
    std::fs::create_dir(all.join("fit-mine")).unwrap();
    let target = h.dir.path().join("elsewhere");
    std::fs::create_dir(&target).unwrap();
    std::fs::write(target.join("keep.gguf"), b"kept").unwrap();
    std::os::unix::fs::symlink(&target, all.join("fit-fedcba9876543210")).unwrap();
    for p in [
        ours.join("M-00001-of-00002.gguf"),
        all.join("notes.txt"),
        all.join("fit-mine"),
        target.join("keep.gguf"),
        all.join("fit-fedcba9876543210"),
    ] {
        h.made(&p);
    }
    let (_s, _ends) = supervisor(&h, Hub { base: "http://127.0.0.1:9".into() }, &[]);
    let mut stays = left(&h);
    stays.sort();
    assert_eq!(stays, ["fit-fedcba9876543210", "fit-mine", "notes.txt"]);
    assert_eq!(std::fs::read(target.join("keep.gguf")).unwrap(), b"kept");
}

// ------------------------------------------------------------------- pulls

/// The digest of `n` bytes of `fill`: what the stand-in Runner writes.
fn filled(fill: u8, n: u64) -> String {
    sha(&vec![fill; n as usize])
}

/// A split model at the stand-in Hub, with the digest of what the stand-in Runner writes for each part when
/// `digests` is set. Its parts' names.
fn split_model(hub: &StandIn, sizes: &[u64], digests: bool) -> Vec<String> {
    let n = sizes.len();
    let names: Vec<String> = (1..=n).map(|i| format!("Q4/M-Q4-{i:05}-of-{n:05}.gguf")).collect();
    for (name, size) in names.iter().zip(sizes) {
        hub.put(name, blob(*size, 4096));
        if digests {
            hub.state.lock().unwrap().digests.insert(name.clone(), filled(7, *size));
        }
    }
    names
}

/// What the stand-in Runner's pull does: every part as listed, a quarter MiB at a time.
fn instructions(names: &[String], sizes: &[u64], step_ms: u64) -> Value {
    let files: Vec<Value> = names.iter().zip(sizes).map(|(n, s)| json!({"name": n, "bytes": s, "fill": 7})).collect();
    json!({"files": files, "step": 256 << 10, "step_ms": step_ms})
}

/// A home whose Runner pulls into a cache of the test's own, as `how` says, and a supervisor that asks `hub`.
fn pulling(hub: &StandIn, how: &Value) -> (Home, Arc<Supervisor>, Ends, std::path::PathBuf) {
    pulling_with(hub, how, |_| {})
}

/// The same, with limits of the test's own.
fn pulling_with(
    hub: &StandIn,
    how: &Value,
    limits: impl FnOnce(&mut dojo_runner::limits::Limits),
) -> (Home, Arc<Supervisor>, Ends, std::path::PathBuf) {
    let mut h = Home::new();
    // Progress is told more often than a person needs, so that a short pull shows it on the way.
    h.limits.progress_every = Duration::from_millis(20);
    limits(&mut h.limits);
    let cache = h.dir.path().join("hf-cache");
    std::fs::create_dir_all(&cache).unwrap();
    std::fs::write(cache.join(".fake-pull.json"), how.to_string()).unwrap();
    h.made(&cache.join(".fake-pull.json"));
    let (s, ends) = supervisor(&h, hub.hub(), &[("RUNNER_HF_CACHE", cache.to_str().unwrap()), ("HF_TOKEN", "stand-in-token")]);
    (h, s, ends, cache)
}

fn ran(cache: &std::path::Path) -> Option<Value> {
    std::fs::read_to_string(cache.join(".fake-pull-ran")).ok().map(|t| serde_json::from_str(&t).unwrap())
}

fn error(op: &Operation) -> (Phase, Code, String) {
    let e = op.error.clone().unwrap_or_else(|| panic!("no error: {op:?}"));
    (op.phase, e.code, e.message)
}

/// The flow a shell follows: a fit, and then a pull of what it read. Every part agrees with the Hub's digest,
/// and progress is told on the way.
#[test]
fn a_pull_is_held_to_the_fits_revision_and_every_part_agrees_with_the_hubs_digest() {
    let hub = StandIn::new();
    let sizes = [3 * MIB, MIB];
    let names = split_model(&hub, &sizes, true);
    let (_h, s, _ends, cache) = pulling(&hub, &instructions(&names, &sizes, 30));

    let fit = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    assert_eq!(fit["answer"].as_str(), Some("fits"), "{fit}");
    assert!(ran(&cache).is_none(), "a fit never pulls");
    let revision = fit["question"]["revision"].as_str().unwrap();
    let files: Vec<String> = serde_json::from_value(fit["question"]["files"].clone()).unwrap();

    let op = s.pull("o/m:Q4", revision, Some(files.clone())).unwrap();
    assert_eq!((op.kind, op.target.as_str()), (Kind::Pull, "o/m:Q4"));
    // The same pull while it runs is that one. Another revision of it is refused.
    assert_eq!(s.pull("o/m:Q4", revision, Some(files)).unwrap().operation_id, op.operation_id);
    assert_eq!(s.pull("o/m:Q4", &"f".repeat(40), None).unwrap_err().code, Code::Busy);

    let mut seen = std::collections::BTreeSet::new();
    let end = loop {
        let o = s.operation(&op.operation_id, false).unwrap();
        if let Some(p) = &o.progress {
            assert_eq!(p.total_bytes, Some(4 * MIB));
            seen.insert(p.done_bytes);
        }
        if o.phase.over() {
            break o;
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(end.phase, Phase::Done, "{:?}", end.error);
    assert!(seen.len() > 3, "progress on the way: {seen:?}");
    assert_eq!(end.progress.unwrap().done_bytes, 4 * MIB);
    let r = end.result.unwrap();
    assert_eq!((r["check"].as_str(), r["revision"].as_str(), &r["size_bytes"]), (Some("sha256"), Some(REV), &json!(4 * MIB)), "{r}");
    assert!(r["files"].as_array().unwrap().iter().all(|f| f["check"] == "sha256"), "{r}");
    assert!(r["path"].as_str().unwrap().ends_with("/o--m/Q4/M-Q4-00001-of-00002.gguf"), "{r}");
    assert_eq!(ran(&cache).unwrap()["args"], json!(["--pull", "o/m:Q4", "--json"]));
    assert!(!r.to_string().contains("stand-in-token"));
}

/// Before Runner runs, the Hub must still be at the accepted revision, and the name must mean the same parts.
/// Otherwise Runner is not run at all.
#[test]
fn a_pull_is_refused_before_runner_runs_when_the_hub_moved_or_means_other_files() {
    let hub = StandIn::new();
    let sizes = [MIB, MIB];
    let names = split_model(&hub, &sizes, true);
    let (_h, s, _ends, cache) = pulling(&hub, &instructions(&names, &sizes, 0));

    let old = "a".repeat(40);
    let moved = done(&s, &s.pull("o/m:Q4", &old, None).unwrap());
    let (phase, code, message) = error(&moved);
    assert_eq!((phase, code), (Phase::Failed, Code::ModelChanged), "{message}");
    let details = &moved.error.as_ref().unwrap().details;
    assert_eq!((&details["accepted_revision"], &details["hub_revision"], &details["fetched"]), (&json!(old), &json!(REV), &json!(false)));
    assert!(message.contains("Ask the fit again"), "{message}");

    let other = done(&s, &s.pull("o/m:Q4", REV, Some(vec![names[0].clone()])).unwrap());
    assert_eq!(error(&other).1, Code::ModelChanged);
    assert_eq!(other.error.as_ref().unwrap().details["hub_files"], json!(names));
    assert_eq!(other.error.as_ref().unwrap().details["fetched"], json!(false));

    let none = done(&s, &s.pull("o/m:Q9", REV, None).unwrap());
    assert_eq!(error(&none).1, Code::ModelNotFound);
    assert!(ran(&cache).is_none(), "Runner never ran: {:?}", ran(&cache));

    for (model, revision, files, field) in [
        ("o/m", "abc", None, "revision"),
        ("o/m", REV, Some(vec!["../x.gguf".to_string()]), "files"),
        ("o/m", REV, Some(vec![]), "files"),
        ("o/../m", REV, None, "model"),
    ] {
        let e = s.pull(model, revision, files).unwrap_err();
        assert_eq!((e.code, e.details.get("field").and_then(Value::as_str)), (Code::InvalidRequest, Some(field)), "{e:?}");
    }
}

/// After Runner: every part once, nothing else, the Hub's size, and the Hub's digest. A part of the same size
/// with other bytes is caught by its digest.
#[test]
fn what_runner_fetched_is_held_to_every_part_once_and_to_its_digest() {
    for (change, said) in [
        (json!({"fill": 8}), "with other bytes than the Hub's digest"),
        (json!({"unreported": true}), "M-Q4-00002-of-00002.gguf not at all"),
        (json!({"twice": true}), "M-Q4-00002-of-00002.gguf 2 times"),
        (json!({"report_name": "Q4/other.gguf"}), "not one of the parts"),
    ] {
        let hub = StandIn::new();
        let sizes = [MIB, MIB];
        let names = split_model(&hub, &sizes, true);
        let mut how = instructions(&names, &sizes, 0);
        for (k, v) in change.as_object().unwrap() {
            how["files"][1][k] = v.clone();
        }
        let (_h, s, _ends, cache) = pulling(&hub, &how);
        let op = done(&s, &s.pull("o/m:Q4", REV, Some(names.clone())).unwrap());
        let (phase, code, message) = error(&op);
        assert_eq!((phase, code), (Phase::Failed, Code::ModelChanged), "{change}: {message}");
        assert!(message.contains(said) && message.contains("stays in Runner's cache"), "{change}: {message}");
        assert!(op.result.is_none() && ran(&cache).is_some(), "{change}");
        assert_eq!(op.error.as_ref().unwrap().details["fetched"], json!(true), "{change}");
    }
}

/// The weaker case: a part without a digest at the Hub is held to its size only. That is said, and never
/// called checked; and a Hub that moved meanwhile fails it, since nothing tells its bytes from others.
#[test]
fn a_part_without_a_digest_is_size_only_and_a_hub_that_moved_meanwhile_fails_it() {
    let hub = StandIn::new();
    let names = split_model(&hub, &[MIB], false);
    let (_h, s, _ends, _cache) = pulling(&hub, &instructions(&names, &[MIB], 0));
    let op = done(&s, &s.pull("o/m:Q4", REV, None).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    let r = op.result.unwrap();
    assert_eq!((r["check"].as_str(), r["files"][0]["check"].as_str()), (Some("size_only"), Some("size_only")), "{r}");

    for digests in [false, true] {
        let hub = StandIn::new();
        let names = split_model(&hub, &[2 * MIB], digests);
        let (_h, s, _ends, cache) = pulling(&hub, &instructions(&names, &[2 * MIB], 60));
        let op = s.pull("o/m:Q4", REV, None).unwrap();
        until("Runner runs", Duration::from_secs(10), || ran(&cache).is_some());
        hub.state.lock().unwrap().sha = "b".repeat(40);
        let op = done(&s, &op);
        if digests {
            // The digests say these are the bytes the fit read, wherever the repository went since.
            assert_eq!((op.phase, op.result.as_ref().unwrap()["check"].as_str()), (Phase::Done, Some("sha256")), "{:?}", op.error);
        } else {
            let (phase, code, message) = error(&op);
            assert_eq!((phase, code), (Phase::Failed, Code::ModelChanged), "{message}");
            assert!(message.contains("after the pull") && message.contains("cannot be told"), "{message}");
            assert_eq!(op.error.as_ref().unwrap().details["fetched"], json!(true));
            assert!(op.result.is_none());
        }
    }
}

/// What Runner said is not shown: it can name a signed address or carry a token. The error says so, in this
/// program's words, and neither the operation nor the log holds any of it.
#[test]
fn a_failed_pull_shows_nothing_that_runner_said() {
    let hub = StandIn::new();
    let names = split_model(&hub, &[MIB], true);
    let mut how = instructions(&names, &[MIB], 0);
    how["exit"] = json!(1);
    how["stderr"] = json!([
        "hf: GET https://cdn.example.com/x?X-Sig=signedsecret",
        "authorization: Bearer stand-in-token",
        format!("curl: (22) 403 at https://user{}pw@cdn.example.com/x", ':'),
    ]);
    let (h, s, _ends, _cache) = pulling(&hub, &how);
    let op = done(&s, &s.pull("o/m:Q4", REV, None).unwrap());
    let (phase, code, message) = error(&op);
    assert_eq!((phase, code), (Phase::Failed, Code::DownloadFailed), "{message}");
    assert!(message.contains("exit code 1") && message.contains("not shown here"), "{message}");
    let log = std::fs::read_to_string(h.paths.logs().join("events.jsonl")).unwrap_or_default();
    for said in [serde_json::to_string(&op).unwrap(), log] {
        for secret in ["signedsecret", "stand-in-token", "X-Sig", "cdn.example.com", "pw@"] {
            assert!(!said.contains(secret), "{secret} in {said}");
        }
    }
}

#[test]
fn a_stalled_pull_times_out_and_releases_the_repository() {
    let hub = StandIn::new();
    let names = split_model(&hub, &[2 * MIB], true);
    let mut how = instructions(&names, &[2 * MIB], 0);
    how["hang"] = json!(true);
    let (_h, s, _ends, cache) = pulling_with(&hub, &how, |l| l.download_stall = Duration::from_secs(2));
    let op = s.pull("o/m:Q4", REV, None).unwrap();
    until("pull started", Duration::from_secs(10), || ran(&cache).is_some_and(|r| r["child"].is_u64()));
    let ids = ran(&cache).unwrap();
    until("pull timed out", Duration::from_secs(6), || s.operation(&op.operation_id, false).unwrap().phase.over());
    let failure = done(&s, &op).error.unwrap();
    assert_eq!(failure.code, Code::DownloadFailed);
    assert!(failure.retryable && failure.message.contains("stalled"));
    for key in ["pid", "child"] {
        until("process exited", Duration::from_secs(5), || !alive(ids[key].as_u64().unwrap() as u32));
    }
    how["hang"] = json!(false);
    std::fs::write(cache.join(".fake-pull.json"), how.to_string()).unwrap();
    let next = s.pull("o/m:Q4", REV, None).unwrap();
    assert_eq!(done(&s, &next).phase, Phase::Done);
}

/// Runner checks a whole part's digest before it renames it and writes nothing meanwhile. With parts still to
/// come, that quiet is not a stall, even when it lasts longer than a stall may.
#[test]
fn a_digest_check_before_the_next_part_is_not_a_stall() {
    let hub = StandIn::new();
    let sizes = [MIB, MIB];
    let names = split_model(&hub, &sizes, true);
    let mut how = instructions(&names, &sizes, 0);
    how["verify_ms"] = json!(2000);
    let (_h, s, _ends, _cache) = pulling_with(&hub, &how, |l| l.download_stall = Duration::from_millis(700));
    let op = done(&s, &s.pull("o/m:Q4", REV, None).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
}

/// Runner removes a `.part` left by an earlier pull before it fetches that part again. The cache then holds less
/// than it did, and the pull is still seen to go on.
#[test]
fn a_part_fetched_again_from_the_start_is_not_a_stall() {
    let hub = StandIn::new();
    let sizes = [2 * MIB];
    let names = split_model(&hub, &sizes, true);
    let mut how = instructions(&names, &sizes, 200);
    how["start_ms"] = json!(300);
    let (_h, s, _ends, cache) = pulling_with(&hub, &how, |l| l.download_stall = Duration::from_millis(700));
    let earlier = cache.join("o--m").join(format!("{}.part", names[0]));
    std::fs::create_dir_all(earlier.parent().unwrap()).unwrap();
    std::fs::write(&earlier, vec![7u8; (3 * MIB / 2) as usize]).unwrap();
    let op = done(&s, &s.pull("o/m:Q4", REV, None).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
}

/// A cancel ends Runner and what it started, and what was fetched stays in Runner's cache.
#[test]
fn a_cancelled_pull_ends_runner_and_its_child_and_keeps_what_was_fetched() {
    let hub = StandIn::new();
    let names = split_model(&hub, &[2 * MIB], true);
    let mut how = instructions(&names, &[2 * MIB], 0);
    how["hang"] = json!(true);
    let (_h, s, _ends, cache) = pulling(&hub, &how);
    let op = s.pull("o/m:Q4", REV, None).unwrap();
    until("Runner and its child run", Duration::from_secs(10), || ran(&cache).is_some_and(|r| r["child"].is_u64()));
    let said = ran(&cache).unwrap();
    let (runner, child) = (said["pid"].as_u64().unwrap() as u32, said["child"].as_u64().unwrap() as u32);
    assert!(alive(runner) && alive(child));
    s.cancel(&op.operation_id).unwrap();
    let op = done(&s, &op);
    assert_eq!(op.phase, Phase::Cancelled, "{:?}", op.error);
    until("Runner and its child are gone", Duration::from_secs(15), || !alive(runner) && !alive(child));
    let part = cache.join("o--m/Q4/M-Q4-00001-of-00001.gguf.part");
    assert_eq!(std::fs::metadata(&part).map(|m| m.len()).ok(), Some(256 << 10), "{}", part.display());
}

/// Only the same request joins a pull that runs: the same target, revision and files. Any other pull of the
/// repository is busy until that one is over, since two Runners would write the same files.
#[test]
fn only_the_same_request_joins_a_running_pull_and_every_other_waits() {
    let hub = StandIn::new();
    let sizes = [2 * MIB];
    let names = split_model(&hub, &sizes, true);
    hub.put("Q8/M-Q8.gguf", blob(MIB, 4096));
    let (_h, s, _ends, cache) = pulling(&hub, &instructions(&names, &sizes, 60));
    let op = s.pull("o/m:Q4", REV, Some(names.clone())).unwrap();
    assert_eq!(s.pull("o/m:Q4", REV, Some(names.clone())).unwrap().operation_id, op.operation_id);
    for (model, files) in
        [("o/m:Q4", None), ("o/m:Q4", Some(vec!["Q4/other.gguf".to_string()])), ("o/m:Q8", None), ("O/M:Q4", Some(names.clone()))]
    {
        let e = s.pull(model, REV, files.clone()).unwrap_err();
        assert!(e.code == Code::Busy && e.message.contains(&op.operation_id), "{model} {files:?}: {e:?}");
    }
    let op = done(&s, &op);
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    assert!(ran(&cache).is_some());
    // Over, so another may begin.
    let next = s.pull("o/m:Q4", REV, None).unwrap();
    assert_ne!(next.operation_id, op.operation_id);
    assert_eq!(done(&s, &next).phase, Phase::Done);
}

/// A cancelled pull whose Runner takes its time to end still holds the repository: an identical request is busy
/// until its worker has ended Runner and its child, and only then begins anew.
#[test]
fn a_cancelled_pull_holds_its_repository_until_its_runner_has_ended() {
    let hub = StandIn::new();
    let names = split_model(&hub, &[2 * MIB], true);
    let mut how = instructions(&names, &[2 * MIB], 0);
    (how["hang"], how["ignore_term"]) = (json!(true), json!(true));
    // Runner ignores SIGTERM here, so the grace runs out before SIGKILL ends it.
    let (_h, s, _ends, cache) = pulling_with(&hub, &how, |l| l.stop_kill_after = Duration::from_millis(1500));

    let op = s.pull("o/m:Q4", REV, None).unwrap();
    until("Runner and its child run", Duration::from_secs(10), || ran(&cache).is_some_and(|r| r["child"].is_u64()));
    let said = ran(&cache).unwrap();
    let (runner, child) = (said["pid"].as_u64().unwrap() as u32, said["child"].as_u64().unwrap() as u32);
    s.cancel(&op.operation_id).unwrap();
    let e = s.pull("o/m:Q4", REV, None).unwrap_err();
    assert!(e.code == Code::Busy && e.message.contains("cancelled and is still ending"), "{e:?}");
    assert!(alive(runner), "the grace has not run out yet");
    let op = done(&s, &op);
    assert_eq!(op.phase, Phase::Cancelled, "{:?}", op.error);
    // Its phase is over only once its worker has ended Runner and its child.
    assert!(!alive(runner), "Runner {runner} runs on after its cancel");
    until("the child is gone", Duration::from_secs(5), || !alive(child));
    let again = s.pull("o/m:Q4", REV, None).unwrap();
    assert_ne!(again.operation_id, op.operation_id);
    s.cancel(&again.operation_id).unwrap();
    assert_eq!(done(&s, &again).phase, Phase::Cancelled);
}

/// Sizes from the Hub whose sum no number holds: the fit answers, with no download size, and panics nowhere.
#[test]
fn listed_sizes_that_no_number_holds_give_no_download_size() {
    let hub = StandIn::new();
    let huge = u64::MAX / 2 + 1;
    hub.put("Q4/M-Q4-00001-of-00002.gguf", blob(huge, 4096));
    hub.put("Q4/M-Q4-00002-of-00002.gguf", blob(huge, 4096));
    let h = Home::new();
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);
    let v = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    assert_eq!((v["answer"].as_str(), &v["download_bytes"], &v["disk_short"]), (Some("fits"), &Value::Null, &Value::Null), "{v}");
}

/// A shutdown takes a stalled pull back, and ends its Runner and the child it started: at once when Runner goes
/// on SIGTERM, and after the grace when it does not. It does not wait for the download.
#[test]
fn a_shutdown_ends_a_stalled_pull_with_its_runner_and_child() {
    for ignore_term in [false, true] {
        let hub = StandIn::new();
        let names = split_model(&hub, &[2 * MIB], true);
        let mut how = instructions(&names, &[2 * MIB], 0);
        (how["hang"], how["ignore_term"]) = (json!(true), json!(ignore_term));
        let (_h, s, _ends, cache) = pulling_with(&hub, &how, |l| l.stop_kill_after = Duration::from_millis(1000));
        let op = s.pull("o/m:Q4", REV, None).unwrap();
        until("Runner and its child run", Duration::from_secs(10), || ran(&cache).is_some_and(|r| r["child"].is_u64()));
        let said = ran(&cache).unwrap();
        let (runner, child) = (said["pid"].as_u64().unwrap() as u32, said["child"].as_u64().unwrap() as u32);
        let started = std::time::Instant::now();
        s.shutdown(true).unwrap();
        let took = started.elapsed();
        let most = if ignore_term { Duration::from_millis(3000) } else { Duration::from_millis(1000) };
        assert!(took < most, "ignore_term {ignore_term}: {took:?}");
        if ignore_term {
            assert!(took >= Duration::from_millis(1000), "SIGKILL only after the grace: {took:?}");
        }
        let op = s.operation(&op.operation_id, false).unwrap();
        assert_eq!(op.phase, Phase::Cancelled, "{:?}", op.error);
        assert!(!alive(runner), "Runner {runner} runs on after the shutdown");
        until("the child is gone", Duration::from_secs(5), || !alive(child));
    }
}

#[test]
fn closing_the_client_ends_both_kinds_of_automatic_profile_preview() {
    let h = Home::new();
    let model = h.profile("slow", json!({"fit_ms": 4000}), json!({"context": {"mode": "auto"}}));
    guard::clear(h.dir.path());
    let outside = h.outside();
    let only = dojo_runner::server::only_one(&h.paths).unwrap().expect("free lock");
    let s = Supervisor::new(h.paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), outside);
    let _ends = Ends(s.clone());
    let (bg, paths) = (s.clone(), h.paths.clone());
    std::thread::spawn(move || {
        let _ = dojo_runner::server::serve(bg, &paths, only);
    });
    until("socket answers", Duration::from_secs(5), || dojo_runner::client::Client::find(&h.paths).ok().flatten().is_some());
    let me = std::process::id().to_string();
    let path = model.display().to_string();
    let asking = || children(&me).into_iter().any(|(_, c)| c.contains("--info fit") && c.contains(&path));
    let mut late = vec![];
    for op in ["fit.check", "profile.options"] {
        let mut raw = UnixStream::connect(h.paths.socket()).unwrap();
        request(&mut raw, json!({"id": "p", "op": op, "params": {"profile_id": "slow"}}));
        until("the fit starts", Duration::from_secs(10), &asking);
        drop(raw);
        let began = std::time::Instant::now();
        until("the fit ends", Duration::from_secs(10), || !asking());
        if began.elapsed() >= Duration::from_secs(2) {
            late.push(op);
        }
    }
    assert!(late.is_empty(), "still running after disconnect: {late:?}");
}

// ------------------------------------------------------------ fetched at a start

/// A profile of a model from the Hub, held to its accepted fit, with no file yet.
fn hub_profile(s: &Arc<Supervisor>, id: &str, repo: &str, fit: &Value) {
    let model = json!({"source": "hub", "repo": repo, "tag": "Q4", "revision": fit["question"]["revision"], "files": fit["question"]["files"], "path": null});
    let profile = json!({"schema": "dojo.runner.profile.v1", "profile_id": id, "model": model, "server": {}});
    s.profile_request(dojo_runner::profiles::Request::Save { profile, base_revision: None }).unwrap();
}

/// Waits for an operation's end, and says whether it was seen fetching on the way.
fn ended(s: &Arc<Supervisor>, id: &str) -> (Operation, bool) {
    let mut fetching = false;
    loop {
        let o = s.operation(id, false).unwrap();
        fetching |= o.phase == Phase::Fetching;
        if o.phase.over() {
            return (o, fetching);
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn fetching(s: &Arc<Supervisor>, id: &str) -> String {
    let mut pull = String::new();
    for _ in 0..500 {
        let o = s.operation(id, false).unwrap();
        if o.phase == Phase::Fetching
            && let Some(p) = o.waiting_for.first()
        {
            pull = p.clone();
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(!pull.is_empty(), "{id} never fetched");
    pull
}

/// A start of a Hub profile whose file is not here fetches it, held to the revision and the files of its accepted
/// fit, and serves the file Runner put in its cache. The download is said to be whole, by the Hub's digests.
#[test]
fn a_hub_profiles_file_is_fetched_at_its_start_held_to_its_fit_and_served_from_there() {
    let hub = StandIn::new();
    let sizes = [3 * MIB, MIB];
    let names = split_model(&hub, &sizes, true);
    let (_h, s, _ends, cache) = pulling(&hub, &instructions(&names, &sizes, 20));
    let fit = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    hub_profile(&s, "hubbed", "o/m", &fit);
    let op = s.start("hubbed", Some("hubbed"), None, StartedBy::Cli).unwrap();
    let (end, was_fetching) = ended(&s, &op.operation_id);
    assert_eq!(end.phase, Phase::Done, "{:?}", end.error);
    assert!(was_fetching, "the start shows its fetch");
    assert_eq!(ran(&cache).unwrap()["args"], json!(["--pull", "o/m:Q4", "--json"]));
    let first = cache.join("o--m/Q4/M-Q4-00001-of-00002.gguf");
    let view = s.profile_request(dojo_runner::profiles::Request::Resolve { profile_id: "hubbed".into() }).unwrap();
    assert_eq!(view["model_present"], true, "{view}");
    assert!(view["args"].as_array().unwrap().contains(&json!(first)));
    let given = std::fs::read_to_string(format!("{}.env", first.display())).unwrap();
    assert!(given.contains(&format!("-m {}", first.display())), "{given}");
    let v = serde_json::to_value(s.instances().unwrap().into_iter().find(|i| i.name == "hubbed").unwrap()).unwrap();
    let a = &v["artifact"];
    assert_eq!((&a["path"], &a["check"]), (&json!(first), &json!("hub_sha256")), "{v}");
    assert_eq!((&a["fetched"]["revision"], &a["fetched"]["check"]), (&json!(REV), &json!("sha256")));
    assert!(a["fetched"]["files"].as_array().unwrap().iter().all(|f| f["check"] == "sha256" && f.get("path").is_none()), "{a}");
    assert!(!v.to_string().contains("stand-in-token"));
    assert!(v["restart_needed"].as_array().unwrap().is_empty(), "the profile is as it was started: {v}");
    // Started again while every part is as the fetch left it: nothing is fetched, and nothing asked of the Hub.
    std::fs::remove_file(cache.join(".fake-pull-ran")).unwrap();
    let asked = hub.seen().len();
    let op = s.stop(Kind::Restart, "hubbed", true, None).unwrap();
    assert_eq!(ended(&s, &op.operation_id).0.phase, Phase::Done);
    assert!(ran(&cache).is_none(), "a fetch whose parts are as they were is not made again");
    assert_eq!(hub.seen().len(), asked);
    let v = serde_json::to_value(s.instances().unwrap().into_iter().find(|i| i.name == "hubbed").unwrap()).unwrap();
    assert_eq!(v["artifact"]["check"], json!("hub_sha256"));
    // A part that changed since is fetched again, which Runner checks against the Hub's digest.
    let second = cache.join("o--m/Q4/M-Q4-00002-of-00002.gguf");
    // A replacement may have the original size and modification time, as with a restored backup.
    let before = std::fs::metadata(&second).unwrap();
    let replacement = second.with_extension("other");
    let file = std::fs::File::create(&replacement).unwrap();
    file.set_len(before.len()).unwrap();
    file.set_modified(before.modified().unwrap()).unwrap();
    drop(file);
    std::fs::rename(replacement, &second).unwrap();
    let op = s.stop(Kind::Restart, "hubbed", true, None).unwrap();
    assert_eq!(ended(&s, &op.operation_id).0.phase, Phase::Done);
    assert!(ran(&cache).is_some(), "a part changed: fetched again");
}

/// Two starts that need the same file wait for one fetch. One that is cancelled leaves it to the other; a fetch
/// that only a cancelled start waited for is taken back, and one that a person asked for is not.
#[test]
fn starts_share_one_fetch_and_a_cancel_takes_back_only_what_nobody_else_waits_for() {
    let hub = StandIn::new();
    let sizes = [3 * MIB, MIB];
    let names = split_model(&hub, &sizes, true);
    let (_h, s, _ends, _cache) = pulling(&hub, &instructions(&names, &sizes, 150));
    let fit = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    hub_profile(&s, "shared", "o/m", &fit);
    let a = s.start("a", Some("shared"), None, StartedBy::Cli).unwrap();
    let b = s.start("b", Some("shared"), None, StartedBy::Cli).unwrap();
    let pull = fetching(&s, &a.operation_id);
    assert_eq!(fetching(&s, &b.operation_id), pull, "one fetch for both");
    s.cancel(&a.operation_id).unwrap();
    assert_eq!(ended(&s, &a.operation_id).0.error.map(|e| e.code), Some(Code::Cancelled));
    let (end, _) = ended(&s, &b.operation_id);
    assert_eq!(end.phase, Phase::Done, "{:?}", end.error);
    assert_eq!(s.operation(&pull, false).unwrap().phase, Phase::Done);

    // Alone, the start's cancel takes its fetch back.
    hub_profile(&s, "alone", "o/n", &fit);
    let c = s.start("c", Some("alone"), None, StartedBy::Cli).unwrap();
    let pull = fetching(&s, &c.operation_id);
    s.cancel(&c.operation_id).unwrap();
    assert_eq!(ended(&s, &c.operation_id).0.error.map(|e| e.code), Some(Code::Cancelled));
    let (taken, _) = ended(&s, &pull);
    assert_eq!(taken.error.map(|e| e.code), Some(Code::Cancelled), "{:?}", taken.phase);

    // A fetch a person asked for goes on.
    hub_profile(&s, "asked", "o/k", &fit);
    let files: Vec<String> = serde_json::from_value(fit["question"]["files"].clone()).unwrap();
    let person = s.pull("o/k:Q4", REV, Some(files)).unwrap();
    let d = s.start("d", Some("asked"), None, StartedBy::Cli).unwrap();
    assert_eq!(fetching(&s, &d.operation_id), person.operation_id);
    s.cancel(&d.operation_id).unwrap();
    assert_eq!(ended(&s, &d.operation_id).0.error.map(|e| e.code), Some(Code::Cancelled));
    assert_eq!(ended(&s, &person.operation_id).0.phase, Phase::Done);
}

/// A fetch that held a part to its size only, as the Hub gives no digest for it, starts nothing, and says where
/// the file is.
#[test]
fn a_fetch_held_to_sizes_only_starts_nothing() {
    let hub = StandIn::new();
    let sizes = [MIB];
    let names = split_model(&hub, &sizes, false);
    let (_h, s, _ends, cache) = pulling(&hub, &instructions(&names, &sizes, 0));
    let fit = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    hub_profile(&s, "sized", "o/m", &fit);
    let op = s.start("sized", Some("sized"), None, StartedBy::Cli).unwrap();
    let (end, _) = ended(&s, &op.operation_id);
    let (phase, code, message) = error(&end);
    assert_eq!((phase, code), (Phase::Failed, Code::ModelUnverified), "{message}");
    let file = cache.join("o--m/Q4/M-Q4-00001-of-00001.gguf");
    assert!(message.contains(&file.display().to_string()) && message.contains("sizes only"), "{message}");
    assert!(file.is_file() && !std::path::Path::new(&format!("{}.env", file.display())).exists(), "fetched, and never served");
}

/// A profile that is not from the Hub, or has no accepted fit, never reaches the network: a file that is not
/// there is the start's refusal. A Hub that moved since the fit stops the fetch before Runner runs.
#[test]
fn only_a_hub_profile_with_its_fit_fetches_and_a_hub_that_moved_stops_it() {
    let hub = StandIn::new();
    let sizes = [MIB];
    let names = split_model(&hub, &sizes, true);
    let (h, s, _ends, cache) = pulling(&hub, &instructions(&names, &sizes, 0));
    let gone = h.dir.path().join("gone.gguf");
    for (id, model) in [
        ("local", json!({"source": "local", "path": gone})),
        ("plain", json!({"path": gone})),
        ("unpinned", json!({"source": "hub", "repo": "o/m", "tag": "Q4", "path": gone})),
    ] {
        let profile = json!({"schema": "dojo.runner.profile.v1", "profile_id": id, "model": model, "server": {}});
        s.profile_request(dojo_runner::profiles::Request::Save { profile, base_revision: None }).unwrap();
        let op = s.start(id, Some(id), None, StartedBy::Cli).unwrap();
        assert_eq!(error(&ended(&s, &op.operation_id).0).1, Code::ModelNotFound, "{id}");
    }
    assert!(hub.seen().is_empty(), "nothing asked of the Hub: {:?}", hub.seen());
    assert!(ran(&cache).is_none());

    let fit = s.fit_model(&ask(json!({"model": "o/m:Q4"})), &|| false).unwrap();
    hub_profile(&s, "moved", "o/m", &fit);
    hub.state.lock().unwrap().sha = "f".repeat(40);
    let op = s.start("moved", Some("moved"), None, StartedBy::Cli).unwrap();
    let (phase, code, message) = error(&ended(&s, &op.operation_id).0);
    assert_eq!((phase, code), (Phase::Failed, Code::ModelChanged), "{message}");
    assert!(ran(&cache).is_none(), "Runner was not run");
}

#[test]
fn an_inkling_header_only_previews_the_cpu_until_the_weights_are_present() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.put("Inkling.gguf", blob(40 * MIB, 4096));
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);
    let v = s.fit_model(&ask(json!({"model":"o/m","preview":{"context":"auto","cuda_opt_in":true}})), &|| false).unwrap();
    assert_eq!(v["answer"], "fits", "{v}");
    assert_eq!(v["fit"]["model"]["architecture"], "inkling2_loop");
    assert_eq!(v["fit"]["verdict"]["plan"], "host");
    assert_eq!(v["header_cpu_only"], true);
    assert_eq!(v["cuda_opt_in"], false);
    assert_eq!(v["question"]["inkling2_cuda"], false);
    assert_eq!(hub.ranges(), ["bytes=0-16777215"]);
}

#[test]
fn catalogue_previews_plan_the_selected_context_on_the_pinned_headers() {
    let h = Home::new();
    let hub = StandIn::new();
    hub.put("M.gguf", blob(MIB, 4096));
    let (s, _ends) = supervisor(&h, hub.hub(), &[]);
    for (context, tokens) in [(json!("auto"), 8192), (json!(6144), 6144)] {
        let v = s.fit_model(&ask(json!({"model":"o/m","preview":{"context":context,"cuda_opt_in":true}})), &|| false).unwrap();
        assert_eq!(v["answer"], "fits");
        assert_eq!(v["question"]["files"], json!(["M.gguf"]));
        assert_eq!(v["question"]["revision"], REV);
        assert_eq!(v["question"]["context"], tokens);
        let args = v["launch"]["arguments"].as_array().unwrap();
        assert_eq!(args[6], "MODEL_DIR/M.gguf");
        assert_eq!(args[8], tokens.to_string());
        assert_eq!(v["question"]["inkling2_cuda"], false);
        assert_eq!(v["trained_context"], 8192);
        assert_eq!(v["steps"].as_array().unwrap().last().unwrap()["context"], tokens);
        assert!(v["fit"]["inkling2_cuda"].is_null());
        assert_eq!(v["header_bytes"], MIB);
    }
    assert_eq!(hub.ranges().len(), 2);
    for mode in [json!({"model":"o/m","preview":{"context":0}}), json!({"model":"o/m","gpu":"off","preview":{"context":"auto"}})] {
        assert!(s.fit_model(&ask(mode), &|| false).is_err());
    }
    assert_eq!(hub.ranges().len(), 2);
    assert!(left(&h).is_empty());
}
