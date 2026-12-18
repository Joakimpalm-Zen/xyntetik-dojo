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
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let version = std::fs::read_to_string(std::path::Path::new(&args[0]).with_file_name("version")).unwrap_or("1.25.1".into());
    if args.get(1).map(String::as_str) == Some("--version") {
        if let Ok(ms) = std::fs::read_to_string(std::path::Path::new(&args[0]).with_file_name("version_ms"))
            && let Ok(ms) = ms.trim().parse::<u64>()
        {
            std::thread::sleep(Duration::from_millis(ms));
        }
        println!("runner {}", version.trim());
        return;
    }
    let value = |flag: &str| args.iter().position(|a| a == flag).map(|i| args[i + 1].clone());
    if args.get(1).map(String::as_str) == Some("cached") || value("--info").as_deref() == Some("cached") {
        println!(r#"{{"schema_version":"xyntetik.runner.cached.v1","cache_root":null,"models":[],"errors":[]}}"#);
        return;
    }
    let model = value("-m").expect("-m");
    let how: Value = serde_json::from_str(&std::fs::read_to_string(&model).unwrap()).unwrap();
    if value("--info").as_deref() == Some("fit") {
        std::thread::sleep(Duration::from_millis(how["fit_ms"].as_u64().unwrap_or(0)));
        if let Some(fit) = how.get("fit") {
            println!("{fit}");
            std::process::exit(how["fit_exit"].as_i64().unwrap_or(0) as i32);
        }
        std::process::exit(1);
    }
    let mut env: Vec<String> = std::env::vars().map(|(k, v)| format!("{k}={v}")).collect();
    // What it inherited, before it blocks anything itself.
    env.push(format!("(SIGTERM blocked: {})", SigSet::thread_get_mask().unwrap().contains(Signal::SIGTERM)));
    std::fs::write(format!("{model}.env"), env.join("\n")).unwrap();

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
            c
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
