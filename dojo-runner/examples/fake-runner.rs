//! A stand-in for Runner in the lifecycle tests. Never shipped.
//!
//! The file it gets as its model is JSON and says how it behaves: `load_ms`, `fail` (a line for stderr, then
//! exit 1), `pid` (another pid in its capabilities), `ignore_term`, `ignore_parent`, `reload_ms` (how long a
//! load after an unload takes), `version` in a file beside the program. What it copies of Runner 1.25.1 was seen on the real one: the port is bound after the
//! load, SIGTERM closes it at once, and `/health` has no `resident` with several slots.
use nix::sys::signal::{SigSet, Signal};
use serde_json::{Value, json};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering::SeqCst};
use std::time::Duration;

struct Server {
    active: AtomicI64,
    loaded: AtomicBool,
    loading: AtomicBool,
    reload_ms: u64,
    hung: AtomicBool,
    generation: AtomicU64,
    slots: u64,
    pid: u64,
    context: u64,
    rss_bytes: Option<u64>,
    phys_footprint_bytes: Option<u64>,
    tool_protocol: Option<String>,
    /// `caps`: more fields of `/v1/capabilities`, as Runner 1.26.0 has them (draft, batching, sampling, template).
    caps: Value,
    /// `provenance`: the body of `/v1/runner/provenance`, its `model.load_generation` set to the load's; answered
    /// after `provenance_ms`. How often it was asked is told at `/test/provenance-asked`, and written nowhere: a
    /// file beside the model could be written while a test's home is taken away.
    provenance: Option<Value>,
    provenance_ms: u64,
    asked_provenance: AtomicU64,
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let version = std::fs::read_to_string(std::path::Path::new(&args[0]).with_file_name("version")).unwrap_or("1.25.1".into());
    if args.get(1).map(String::as_str) == Some("--version") {
        if let Ok(ms) = std::fs::read_to_string(std::path::Path::new(&args[0]).with_file_name("version_ms"))
            && let Ok(ms) = ms.trim().parse::<u64>()
        {
            // Says that it is being asked, for a test that changes something meanwhile.
            let _ = std::fs::write(std::path::Path::new(&args[0]).with_file_name("version_asked"), "");
            std::thread::sleep(Duration::from_millis(ms));
        }
        println!("runner {}", version.trim());
        return;
    }
    let value = |flag: &str| args.iter().position(|a| a == flag).map(|i| args[i + 1].clone());
    if args.get(1).map(String::as_str) == Some("cached") || value("--info").as_deref() == Some("cached") {
        let root = std::env::var("RUNNER_HF_CACHE").ok();
        println!("{}", json!({"schema_version": "xyntetik.runner.cached.v1", "cache_root": root, "models": [], "errors": []}));
        return;
    }
    if let Some(target) = value("--pull") {
        pull(&target, &args[1..]);
    }
    let model = value("-m").expect("-m");
    if value("--info").as_deref() == Some("fit") && header(std::path::Path::new(&model)).is_some() {
        header_fit(std::path::Path::new(&model), &args[1..]);
    }
    // A file its pull wrote holds bytes, not instructions: it then serves as it does by default.
    let how: Value = std::fs::read(&model).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or(json!({}));
    if value("--info").as_deref() == Some("fit") {
        std::thread::sleep(Duration::from_millis(how["fit_ms"].as_u64().unwrap_or(0)));
        // `fit_at`: the answer at the context `-c` asks for, where there is one; `fit` otherwise.
        let at = value("-c").and_then(|c| how["fit_at"].get(&c).cloned());
        if let Some(fit) = at.as_ref().or(how.get("fit")) {
            println!("{fit}");
            std::process::exit(how["fit_exit"].as_i64().unwrap_or(0) as i32);
        }
        std::process::exit(1);
    }
    let mut env: Vec<String> = std::env::vars().map(|(k, v)| format!("{k}={v}")).collect();
    // What it inherited, before it blocks anything itself.
    env.push(format!("(SIGTERM blocked: {})", SigSet::thread_get_mask().unwrap().contains(Signal::SIGTERM)));
    // And the words it was started with.
    env.push(format!("(args: {})", args[1..].join(" ")));
    std::fs::write(format!("{model}.env"), env.join("\n")).unwrap();
    // `say_all`: it prints all it was given, on both outputs, as a Runner might when it starts or fails.
    if how["say_all"] == json!(true) {
        let all = env.join(" ");
        println!("given: {all}");
        eprintln!("given: {all}");
    }

    let ignore_term = how["ignore_term"] == json!(true);
    let ends = SigSet::from_iter([Signal::SIGTERM]);
    ends.thread_block().unwrap();
    let server = Arc::new(Server {
        active: AtomicI64::new(0),
        loaded: AtomicBool::new(true),
        loading: AtomicBool::new(false),
        reload_ms: how["reload_ms"].as_u64().unwrap_or(0),
        hung: AtomicBool::new(false),
        generation: AtomicU64::new(1),
        slots: value("--parallel").map_or(1, |v| v.parse().unwrap()),
        pid: how["pid"].as_u64().unwrap_or(std::process::id().into()),
        context: value("-c").map_or(4096, |v| v.parse().unwrap()),
        rss_bytes: how["rss_bytes"].as_u64(),
        phys_footprint_bytes: how["phys_footprint_bytes"].as_u64(),
        tool_protocol: how["tool_protocol"].as_str().map(str::to_string),
        caps: how["caps"].clone(),
        provenance: how.get("provenance").cloned(),
        provenance_ms: how["provenance_ms"].as_u64().unwrap_or(0),
        asked_provenance: AtomicU64::new(0),
    });
    std::thread::spawn(move || {
        loop {
            ends.wait().unwrap();
            if !ignore_term {
                // Not eprintln, which panics when the supervisor's end of the pipe is gone.
                let _ = writeln!(std::io::stderr(), "server: shutting down");
                std::process::exit(0);
            }
        }
    });
    if let Some(parent) = value("--parent-pid").filter(|_| how["ignore_parent"] != json!(true)) {
        let parent = nix::unistd::Pid::from_raw(parent.parse().unwrap());
        std::thread::spawn(move || {
            while nix::sys::signal::kill(parent, None).is_ok() {
                std::thread::sleep(Duration::from_millis(50));
            }
            std::process::exit(0);
        });
    }
    println!("loading {model}");
    std::thread::sleep(Duration::from_millis(how["load_ms"].as_u64().unwrap_or(0)));
    if let Some(line) = how["fail"].as_str() {
        eprintln!("{line}");
        std::process::exit(1);
    }
    let port: u16 = value("--port").unwrap().parse().unwrap();
    let listener = TcpListener::bind(("127.0.0.1", port)).unwrap_or_else(|e| {
        eprintln!("error: cannot bind 127.0.0.1:{port}: is another server on this port? ({e})");
        std::process::exit(1);
    });
    eprintln!("server listening on http://127.0.0.1:{port}");
    for stream in listener.incoming().flatten() {
        let s = server.clone();
        std::thread::spawn(move || answer(&s, stream));
    }
}

/// `--pull REPO:TAG --json`, as the pull tests ask for it in `$RUNNER_HF_CACHE/.fake-pull.json`: `files`, each a
/// `name` in the repository, `bytes` of the byte `fill`, and how it is reported (`report_name`, `report_sha256`,
/// `twice`, `unreported`); `start_ms` before the first, as Runner asks the Hub; `step` bytes at a time with `step_ms`
/// between; `verify_ms` with a whole `.part` before it is renamed, as Runner checks its digest; `hang` after the first step, with a
/// child of its own, and with SIGTERM held off when `ignore_term` is set; `exit`, and `stderr` lines. It says it ran, with its number and its child's, in
/// `.fake-pull-ran`. Files go where Runner puts them: `.part` first, renamed when whole.
fn pull(target: &str, args: &[String]) -> ! {
    use sha2::Digest;
    let cache = std::path::PathBuf::from(std::env::var("RUNNER_HF_CACHE").expect("RUNNER_HF_CACHE"));
    let how: Value = serde_json::from_str(&std::fs::read_to_string(cache.join(".fake-pull.json")).unwrap()).unwrap();
    // `ignore_term`: SIGTERM is held off, here and in the child, which takes the mask along. Only SIGKILL ends them.
    if how["ignore_term"] == json!(true) {
        SigSet::from_iter([Signal::SIGTERM]).thread_block().unwrap();
    }
    let ran = |child: Option<u32>| {
        let said = json!({"args": args, "pid": std::process::id(), "child": child});
        // The polling test must never see a partially written report.
        let pending = cache.join(".fake-pull-ran.tmp");
        std::fs::write(&pending, said.to_string()).unwrap();
        std::fs::rename(pending, cache.join(".fake-pull-ran")).unwrap();
    };
    ran(None);
    let repo = target.split(':').next().unwrap().replace('/', "--");
    let dir = cache.join(&repo);
    let step = how["step"].as_u64().unwrap_or(u64::MAX);
    let mut reported = vec![];
    std::thread::sleep(Duration::from_millis(how["start_ms"].as_u64().unwrap_or(0)));
    for f in how["files"].as_array().unwrap() {
        let (name, bytes, fill) = (f["name"].as_str().unwrap(), f["bytes"].as_u64().unwrap(), f["fill"].as_u64().unwrap_or(0) as u8);
        let file = dir.join(name);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        let part = file.with_file_name(format!("{}.part", file.file_name().unwrap().to_string_lossy()));
        let mut out = std::fs::File::create(&part).unwrap();
        let mut written = 0;
        while written < bytes {
            let n = step.min(bytes - written);
            out.write_all(&vec![fill; n as usize]).unwrap();
            out.flush().unwrap();
            written += n;
            if how["hang"] == json!(true) {
                // Like Runner with its curl: it waits for the child, and the child for nothing.
                let mut child = std::process::Command::new("sleep").arg("300").spawn().unwrap();
                ran(Some(child.id()));
                let _ = child.wait();
                loop {
                    std::thread::sleep(Duration::from_secs(1));
                }
            }
            std::thread::sleep(Duration::from_millis(how["step_ms"].as_u64().unwrap_or(0)));
        }
        drop(out);
        std::thread::sleep(Duration::from_millis(how["verify_ms"].as_u64().unwrap_or(0)));
        std::fs::rename(&part, &file).unwrap();
        let digest: String = sha2::Sha256::digest(vec![fill; bytes as usize]).iter().map(|b| format!("{b:02x}")).collect();
        let shown = dir.join(f["report_name"].as_str().unwrap_or(name));
        let one = json!({
            "path": shown, "size_bytes": bytes,
            "sha256": f["report_sha256"].as_str().map_or(digest, str::to_owned), "verification": "hub_sha256",
        });
        if f["unreported"] != json!(true) {
            reported.push(one.clone());
        }
        if f["twice"] == json!(true) {
            reported.push(one);
        }
    }
    for line in how["stderr"].as_array().into_iter().flatten() {
        eprintln!("{}", line.as_str().unwrap());
    }
    let code = how["exit"].as_i64().unwrap_or(0) as i32;
    if code == 0 {
        let total: u64 = reported.iter().filter_map(|f| f["size_bytes"].as_u64()).sum();
        println!("{}", json!({"path": reported.first().map(|f| f["path"].clone()), "size_bytes": total, "files": reported}));
    }
    std::process::exit(code);
}

/// A model file as the stand-in Hub of the fit tests serves it: `TESTGGUF`, the length of its header (eight
/// bytes, little-endian), and `B` when it is broken. The length the header needs, whether it is broken, and
/// how much of the file is here.
fn header(path: &std::path::Path) -> Option<(u64, bool, u64)> {
    let mut f = std::fs::File::open(path).ok()?;
    let mut b = [0u8; 17];
    f.read_exact(&mut b).ok()?;
    (b[..8] == *b"TESTGGUF").then(|| (u64::from_le_bytes(b[8..16].try_into().unwrap()), b[16] == b'B', f.metadata().unwrap().len()))
}

/// Runner's fit on such a file. Like Runner, it reads every part of a split model from the folder of the first,
/// and says `unreadable` while any header is not all there, or is broken. It says what it was asked, in `args`.
fn header_fit(first: &std::path::Path, args: &[String]) -> ! {
    let name = first.file_name().unwrap().to_str().unwrap();
    let parts: Vec<std::path::PathBuf> = match name.len().checked_sub(20).map(|at| name.split_at(at)) {
        Some((prefix, tail)) if tail.starts_with("-00001-of-") => {
            let n: u32 = tail[10..15].parse().unwrap();
            (1..=n).map(|i| first.with_file_name(format!("{prefix}-{i:05}-of-{n:05}{}", &tail[15..]))).collect()
        }
        _ => vec![first.to_path_buf()],
    };
    let bad = parts.iter().find(|p| !header(p).is_some_and(|(needs, broken, has)| has >= needs && !broken));
    let machine = json!({"available_ram_bytes": 34_359_738_368_u64, "gpu": null});
    let (code, mut fit) = match bad {
        Some(p) => (
            1,
            json!({
                "schema_version": "xyntetik.runner.fit.v1", "runner_version": "1.25.1", "path": first,
                "model": null, "context": null, "estimate": null, "machine": machine,
                "verdict": {"code": "will_not_load", "plan": null, "kv_format": null},
                "refusal": {"code": "unreadable", "message": format!("cannot read the header of {}", p.file_name().unwrap().to_string_lossy())},
                "plans": null, "gates": [], "notes": [], "args": args, "inkling2_cuda": std::env::var("RUNNER_INKLING2_CUDA").ok(),
            }),
        ),
        None => (
            0,
            json!({
                "schema_version": "xyntetik.runner.fit.v1", "runner_version": "1.25.1", "path": first,
                "model": {"architecture": "test", "layers": 4, "split_parts": parts.len()},
                "context": {"requested": null, "effective": 4096, "trained": 8192, "cap": null},
                "estimate": null, "machine": machine,
                "verdict": {"code": "fits", "plan": "host", "kv_format": "f16"},
                "refusal": null, "plans": {"host": {"code": "fits"}, "device": null}, "gates": [], "notes": [], "args": args, "inkling2_cuda": std::env::var("RUNNER_INKLING2_CUDA").ok(),
            }),
        ),
    };
    if first.file_name().unwrap() == "Inkling.gguf" && code == 0 {
        fit["model"]["architecture"] = json!("inkling2_loop");
        if std::env::var("RUNNER_INKLING2_CUDA").as_deref() == Ok("1")
            || (cfg!(target_os = "macos") && std::env::var("RUNNER_INKLING2_METAL").as_deref() != Ok("0"))
        {
            fit["verdict"] = json!({"code":"unknown","plan":"device"});
        }
    }
    println!("{fit}");
    std::process::exit(code);
}

fn answer(s: &Server, mut stream: TcpStream) {
    let mut seen = Vec::new();
    let mut b = [0; 4096];
    while !seen.windows(4).any(|w| w == b"\r\n\r\n") {
        match stream.read(&mut b) {
            Ok(n) if n > 0 => seen.extend_from_slice(&b[..n]),
            _ => return,
        }
    }
    let head = String::from_utf8_lossy(&seen).into_owned();
    let path = head.split(' ').nth(1).unwrap_or("").to_string();
    while s.hung.load(SeqCst) {
        std::thread::sleep(Duration::from_millis(50));
    }
    let loaded = s.loaded.load(SeqCst);
    let resident = if loaded && s.slots == 1 { json!("fake.gguf") } else { Value::Null };
    let body = match path.split('?').next().unwrap() {
        "/test/provenance-asked" => json!(s.asked_provenance.load(SeqCst)),
        "/health" => {
            let mut h = json!({"status": "ok", "version": "1.25.1", "active_requests": s.active.load(SeqCst), "load_generation": s.generation.load(SeqCst)});
            if s.slots == 1 {
                h["resident"] = resident;
            }
            if s.loading.load(SeqCst) {
                h["requests"] = json!([{"phase": "loading"}]);
            }
            if let Some(rss) = s.rss_bytes {
                h["rss_bytes"] = json!(rss);
            }
            if let Some(fp) = s.phys_footprint_bytes {
                h["phys_footprint_bytes"] = json!(fp);
            }
            h
        }
        "/v1/capabilities" => {
            let mut c = json!({"object": "runner.capabilities", "version": "1.25.1", "pid": s.pid, "resident": resident,
                "slots": s.slots, "context": if loaded { s.context } else { 0 }, "models": [{"id": "fake.gguf", "resident": loaded}]});
            if loaded && let Some(tp) = &s.tool_protocol {
                c["tool_protocol"] = json!({"family": tp, "native": tp != "none"});
            }
            for (k, v) in s.caps.as_object().into_iter().flatten() {
                c[k] = v.clone();
            }
            c
        }
        "/v1/runner/provenance" => {
            let n = s.asked_provenance.fetch_add(1, SeqCst) + 1;
            // `provenance_first_only`: only the first answer is slow, so that a later one can come before it.
            if n == 1 || s.caps["provenance_first_only"] != json!(true) {
                std::thread::sleep(Duration::from_millis(s.provenance_ms));
            }
            let mut v = s.provenance.clone().unwrap_or(json!({"object": "runner.provenance", "model": null, "profile": null}));
            // `number_answers`: each answer names which it is, in its device.
            if s.caps["number_answers"] == json!(true) && v["profile"]["device"].is_string() {
                v["profile"]["device"] = json!(format!("{} #{n}", v["profile"]["device"].as_str().unwrap()));
            }
            if loaded && v["model"].is_object() {
                v["model"]["load_generation"] = json!(s.generation.load(SeqCst));
            }
            if !loaded {
                (v["model"], v["profile"]) = (Value::Null, Value::Null);
            }
            v
        }
        "/v1/models" => json!({"object": "list", "data": [{"id": "fake.gguf", "owned_by": "runner"}]}),
        "/unload" => {
            s.loaded.store(false, SeqCst);
            json!({"status": "ok"})
        }
        "/hang" => {
            s.hung.store(true, SeqCst);
            json!({})
        }
        // A turn that takes as many milliseconds as its query says. It loads the model if it has to.
        "/turn" => {
            s.active.fetch_add(1, SeqCst);
            if !s.loaded.load(SeqCst) {
                s.loading.store(true, SeqCst);
                std::thread::sleep(Duration::from_millis(s.reload_ms));
                s.loading.store(false, SeqCst);
                s.loaded.store(true, SeqCst);
                s.generation.fetch_add(1, SeqCst);
            }
            std::thread::sleep(Duration::from_millis(path.split('?').nth(1).unwrap().parse().unwrap()));
            s.active.fetch_sub(1, SeqCst);
            json!({"finish_reason": "stop"})
        }
        _ => json!({"error": "no such path"}),
    }
    .to_string();
    let _ = write!(stream, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
}
