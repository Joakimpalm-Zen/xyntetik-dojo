//! The command line: `dojo-runner`, which `dojo runner ...` will run. Exit codes: 0 done, 1 refused or
//! failed, 2 usage, 3 no supervisor.
use crate::client::Client;
use crate::contract::*;
use crate::limits::Limits;
use crate::server;
use crate::setup::{self, Open, Paths, open_own};
use crate::supervisor::{Outside, Supervisor};
use serde_json::{Value, json};
use signal_hook::consts::{SIGHUP, SIGINT, SIGTERM};
use std::io::Write;

/// How long `machine` waits for the GPU driver, each of its two questions: a look from a window is short.
const MACHINE_DRIVER_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(1);

const USAGE: &str = "usage: dojo-runner COMMAND [--json]

  status [--if-running]          the supervisor, the instances, the attached servers, the operations.
                                 With --if-running it starts no supervisor and makes nothing
  list                           the instances
  start NAME [--profile P] [--port N] [--no-wait]
  start NAME --role primary      for Primary: its local override while one is there, else its profile
  override off | on              set the local override aside as local.saved, or put it back. Never
                                 writes over a file
  stop NAME [--now] [--drain-timeout S] [--no-wait]
  restart NAME [--now] [--drain-timeout S] [--no-wait]
  pause NAME [--now] [--no-wait]
  resume NAME [--force] [--no-wait]
  remove NAME                    take a stopped instance off the list, with its logs
  logs NAME [--lines N] [--follow]
  machine                        this computer's memory and GPUs, read once. It asks and starts no supervisor
  top [NAME]                     live telemetry, memory bars and machine health
  turns [NAME] [--limit N]       recent finished turns, newest first
  events [NAME] [--limit N] [--follow]
                                 recent reliability events, or follow live ones
  watch                          everything that changes, until you stop it
  op ID [--wait]                 one operation
  cancel ID                      take an operation back
  role list | clear helper
  role resolve ROLE_OR_HARNESS    get its address, or the operation starting it
  role set ROLE --profile P      point primary or helper at a profile, or use --endpoint E
  role switch ROLE --profile P [--revision N] [--instance I] [--profile-revision N] [--no-wait]
                                 when both do not fit: stop the role's server after its panes and turns, start
                                 P, and change the role only when P serves; else the old one is started again
  role default HARNESS ROLE      default role for pi or deshi
  profile import                 restore the previous local choice from cache on first use
  profile list | show P | resolve P
  profile options P              which settings this Runner and the model offer P, and what a start would refuse
  profile save FILE              create or update from JSON with the current revision
  profile set P KEY=VALUE ...    edit named settings: name, min_runner, model.*, server.*, limits.*, trust.*
                                 and request_defaults.*
  profile delete P               remove an unused profile
  models [--digests]             the models in Runner's download cache
  fit --profile P                ask Runner whether a local profile fits on this computer
  fit MODEL [-c N] [--kv F] [--slots N]
                                 the same for owner/repo[:TAG] on the Hub, from its header, before a
                                 download. It fetches the first bytes of each file, and nothing more
  pull MODEL --revision R [--no-wait]
                                 fetch it into Runner's cache, held to the revision that its fit read
  version list                   the installed Runners, and the one the next start uses
  version check                  the newest release
  version install V [--no-wait]  fetch a release and put it beside the others
  version select V               use this one: a version, path (the one on your PATH) or newest
  endpoint add URL [--name N]    watch a server that Dojo did not start
  endpoint remove NAME
  ensure                         start the supervisor if none runs, and say where it is
  shutdown [--stop-instances]    end the supervisor
  where                          the folders and the socket that would be used. It starts nothing
  --version

NAME is an instance's name or its id. A stop waits for the running turns, unless --now is given.
";

struct Args {
    words: Vec<String>,
    json: bool,
    flags: Vec<String>,
    values: Vec<(String, String)>,
}

impl Args {
    fn parse(all: impl Iterator<Item = String>) -> Result<Self, String> {
        let mut a = Args { words: vec![], json: false, flags: vec![], values: vec![] };
        let mut all = all;
        while let Some(w) = all.next() {
            match w.as_str() {
                "--json" => a.json = true,
                "--now" | "--no-wait" | "--wait" | "--stop-instances" | "--follow" | "--if-running" | "--digests" | "--force" => {
                    a.flags.push(w)
                }
                "--profile" | "--endpoint" | "--revision" | "--port" | "--drain-timeout" | "--name" | "--lines" | "--role"
                | "--instance" | "--profile-revision" | "--started-at" | "--limit" | "-c" | "--kv" | "--slots" => {
                    let v = all.next().ok_or(format!("{w} needs a value"))?;
                    a.values.push((w, v));
                }
                _ if w.starts_with('-') => return Err(format!("unknown option {w}")),
                _ => a.words.push(w),
            }
        }
        Ok(a)
    }
    /// Only these options go with the command.
    fn only(&self, known: &[&str]) -> Result<(), String> {
        match self.flags.iter().chain(self.values.iter().map(|(k, _)| k)).find(|k| !known.contains(&k.as_str())) {
            Some(k) => Err(format!("{k} does not go with {}", self.words[0])),
            None => Ok(()),
        }
    }
    fn has(&self, flag: &str) -> bool {
        self.flags.iter().any(|f| f == flag)
    }
    fn value(&self, key: &str) -> Option<&str> {
        self.values.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }
    fn number(&self, key: &str) -> Result<Option<u32>, String> {
        self.value(key).map(|v| v.parse().map_err(|_| format!("{key} needs a number"))).transpose()
    }
}

/// What to ask, and whether the answer is an operation to wait for.
fn request(a: &Args) -> Result<(&'static str, Value, bool), String> {
    let words: Vec<&str> = a.words.iter().map(String::as_str).collect();
    let wait = !a.has("--no-wait");
    let stop = |op| -> Result<_, String> {
        a.only(&["--now", "--drain-timeout", "--no-wait"])?;
        let when = if a.has("--now") { "now" } else { "idle" };
        Ok((op, json!({"instance_id": words[1], "when": when, "drain_timeout_s": a.number("--drain-timeout")?}), wait))
    };
    match words.as_slice() {
        ["status"] => a.only(&["--if-running"]).map(|_| ("status", json!({}), false)),
        ["list"] => a.only(&[]).map(|_| ("instance.list", json!({}), false)),
        ["start", name] => {
            a.only(&["--profile", "--port", "--no-wait", "--role"])?;
            let mut p = json!({"name": name, "profile": a.value("--profile"), "port": a.number("--port")?});
            if let Some(role) = a.value("--role") {
                p["role"] = json!(role);
            }
            Ok(("instance.start", p, wait))
        }
        ["override", turn @ ("on" | "off")] => {
            a.only(&[]).map(|_| (if *turn == "on" { "override.on" } else { "override.off" }, json!({}), false))
        }
        ["stop", _] => stop("instance.stop"),
        ["restart", _] => stop("instance.restart"),
        ["pause", name] => {
            a.only(&["--now", "--no-wait"])?;
            let when = if a.has("--now") { "now" } else { "idle" };
            Ok(("instance.pause", json!({"instance_id": name, "when": when}), wait))
        }
        ["resume", name] => {
            a.only(&["--force", "--no-wait"])?;
            Ok(("instance.resume", json!({"instance_id": name, "force": a.has("--force")}), wait))
        }
        ["remove", name] => a.only(&[]).map(|_| ("instance.remove", json!({"instance_id": name}), false)),
        ["logs", name] => {
            a.only(&["--lines", "--follow"])?;
            Ok(("instance.logs", json!({"instance_id": name, "lines": a.number("--lines")?, "follow": a.has("--follow")}), false))
        }
        ["top"] => {
            a.only(&["--endpoint"])?;
            match a.value("--endpoint") {
                Some(ep) => Ok(("telemetry.get", json!({"endpoint_id": ep}), false)),
                None => Ok(("telemetry.get", json!({}), false)),
            }
        }
        ["top", name] => {
            a.only(&[])?;
            Ok(("telemetry.get", json!({"instance_id": name}), false))
        }
        ["turns"] => {
            a.only(&["--limit", "--endpoint"])?;
            let mut p = serde_json::Map::new();
            if let Some(ep) = a.value("--endpoint") {
                p.insert("endpoint_id".into(), json!(ep));
            }
            if let Some(lim) = a.number("--limit")? {
                p.insert("limit".into(), json!(lim));
            }
            Ok(("turn.list", Value::Object(p), false))
        }
        ["turns", name] => {
            a.only(&["--limit"])?;
            let mut p = serde_json::Map::new();
            p.insert("instance_id".into(), json!(name));
            if let Some(lim) = a.number("--limit")? {
                p.insert("limit".into(), json!(lim));
            }
            Ok(("turn.list", Value::Object(p), false))
        }
        ["events"] => {
            a.only(&["--limit", "--follow", "--endpoint"])?;
            if a.has("--follow") {
                if a.value("--limit").is_some() {
                    return Err("--limit does not go with --follow".into());
                }
                return Ok(("watch", json!({"topics": ["event"]}), false));
            }
            let mut p = serde_json::Map::new();
            if let Some(ep) = a.value("--endpoint") {
                p.insert("endpoint_id".into(), json!(ep));
            }
            if let Some(lim) = a.number("--limit")? {
                p.insert("limit".into(), json!(lim));
            }
            Ok(("event.list", Value::Object(p), false))
        }
        ["events", name] => {
            a.only(&["--limit", "--follow"])?;
            if a.has("--follow") {
                if a.value("--limit").is_some() {
                    return Err("--limit does not go with --follow".into());
                }
                return Ok(("watch", json!({"topics": ["event"]}), false));
            }
            let mut p = serde_json::Map::new();
            p.insert("instance_id".into(), json!(name));
            if let Some(lim) = a.number("--limit")? {
                p.insert("limit".into(), json!(lim));
            }
            Ok(("event.list", Value::Object(p), false))
        }
        ["watch"] => a.only(&[]).map(|_| ("watch", json!({}), false)),
        ["cancel", id] => a.only(&[]).map(|_| ("operation.cancel", json!({"operation_id": id}), false)),
        ["role", "resolve", who] => {
            a.only(&[])?;
            let params = if matches!(*who, "pi" | "deshi") { json!({"harness":who}) } else { json!({"role":who}) };
            Ok(("role.resolve", params, false))
        }
        ["role", "list"] => a.only(&[]).map(|_| ("role.list", json!({}), false)),
        ["role", "set", role] => {
            a.only(&["--profile", "--endpoint", "--revision"])?;
            Ok((
                "role.set",
                json!({"role":role,"profile_id":a.value("--profile"),"endpoint_id":a.value("--endpoint"),"base_revision":a.number("--revision")?}),
                false,
            ))
        }
        ["role", "switch", role] => {
            a.only(&["--profile", "--revision", "--instance", "--profile-revision", "--started-at", "--no-wait"])?;
            let profile = a.value("--profile").ok_or("role switch needs --profile P")?;
            let p = json!({"role": role, "profile_id": profile, "base_revision": a.number("--revision")?,
                "instance_id": a.value("--instance"), "profile_revision": a.number("--profile-revision")?,
                "previous_started_at": a.value("--started-at")});
            Ok(("role.switch", p, wait))
        }
        ["role", "clear", role] => {
            a.only(&["--revision"])?;
            Ok(("role.clear", json!({"role":role,"base_revision":a.number("--revision")?}), false))
        }
        ["role", "default", harness, role] => {
            a.only(&["--revision"])?;
            Ok(("role.default", json!({"role":role,"harness":harness,"base_revision":a.number("--revision")?}), false))
        }
        ["profile", "import"] => a.only(&[]).map(|_| ("profile.import", json!({}), false)),
        ["profile", "list"] => a.only(&[]).map(|_| ("profile.list", json!({}), false)),
        ["profile", verb @ ("show" | "resolve" | "delete" | "options"), id] => {
            a.only(&[])?;
            let op = match *verb {
                "show" => "profile.get",
                "resolve" => "profile.resolve",
                "options" => "profile.options",
                _ => "profile.delete",
            };
            Ok((op, json!({"profile_id":id}), false))
        }
        ["profile", "save", file] => {
            use std::io::Read;
            a.only(&[])?;
            let mut data = Vec::new();
            std::fs::File::open(file)
                .and_then(|f| f.take(crate::limits::LINE_MAX as u64 + 1).read_to_end(&mut data))
                .map_err(|e| e.to_string())?;
            if data.len() > crate::limits::LINE_MAX / 2 {
                return Err("profile too large".into());
            }
            serde_json::from_slice::<crate::profile::Profile>(&data).map_err(|e| e.to_string())?;
            let profile: Value = serde_json::from_slice(&data).map_err(|e| e.to_string())?;
            Ok(("profile.save", json!({"base_revision":profile.get("revision"),"profile":profile}), false))
        }
        ["profile", "set", id, changes @ ..] if !changes.is_empty() => {
            a.only(&[])?;
            Ok(("profile.set", json!({"profile_id":id,"changes":changes}), false))
        }
        ["models"] => a.only(&["--digests"]).map(|_| ("inventory.list", json!({"digests": a.has("--digests")}), false)),
        ["fit"] => {
            a.only(&["--profile"])?;
            let id = a.value("--profile").ok_or("fit needs MODEL or --profile P")?;
            Ok(("fit.check", json!({"profile_id": id}), false))
        }
        ["fit", model] => {
            a.only(&["-c", "--kv", "--slots"])?;
            let context = match a.value("-c") {
                Some("auto") => json!("auto"),
                _ => json!(a.number("-c")?),
            };
            let mut p = json!({"model": model, "context": context, "kv": a.value("--kv"), "slots": a.number("--slots")?});
            // What is not given is left to the supervisor, as if it had not been named.
            p.as_object_mut().into_iter().for_each(|o| o.retain(|_, v| !v.is_null()));
            Ok(("fit.check", p, false))
        }
        ["pull", model] => {
            a.only(&["--revision", "--no-wait"])?;
            let revision = a.value("--revision").ok_or("pull needs --revision R: the revision that its fit read")?;
            Ok(("model.pull", json!({"model": model, "revision": revision}), wait))
        }
        ["version", "list"] => a.only(&[]).map(|_| ("version.list", json!({}), false)),
        ["version", "check"] => a.only(&[]).map(|_| ("version.check", json!({"max_age_s": 0}), false)),
        ["version", "install", v] => a.only(&["--no-wait"]).map(|_| ("version.install", json!({"version": v}), wait)),
        ["version", "select", v] => a.only(&[]).map(|_| ("version.select", json!({"version": v}), false)),
        ["op", id] => a.only(&["--wait"]).map(|_| ("operation.get", json!({"operation_id": id, "wait": a.has("--wait")}), false)),
        ["endpoint", "add", url] => a.only(&["--name"]).map(|_| ("endpoint.add", json!({"url": url, "name": a.value("--name")}), false)),
        ["endpoint", "remove", name] => a.only(&[]).map(|_| ("endpoint.remove", json!({"endpoint_id": name}), false)),
        ["shutdown"] => {
            a.only(&["--stop-instances"]).map(|_| ("supervisor.shutdown", json!({"stop_instances": a.has("--stop-instances")}), false))
        }
        _ => Err("no such command".into()),
    }
}

/// Print, and end when nobody reads any more, as after `| head`.
fn put(text: &str) {
    let mut out = std::io::stdout().lock();
    if out.write_all(text.as_bytes()).and_then(|_| out.flush()).is_err() {
        std::process::exit(0);
    }
}

pub fn run() -> i32 {
    let args: Vec<String> = std::env::args_os().skip(1).map(|a| a.to_string_lossy().into_owned()).collect();
    match args.first().map(String::as_str) {
        Some("--version") => {
            put(&format!("dojo-runner {}\n", env!("CARGO_PKG_VERSION")));
            return 0;
        }
        Some("--help" | "-h" | "help") => {
            put(USAGE);
            return 0;
        }
        Some("env-dump") => {
            let _ = std::io::stdout().write_all(&setup::dump_env());
            return 0;
        }
        _ => {}
    }
    let usage = |why: &str| {
        eprintln!("dojo-runner: {why}\n\n{USAGE}");
        2
    };
    let args = match Args::parse(args.into_iter()) {
        Ok(a) if !a.words.is_empty() => a,
        Ok(_) => return usage("a command is needed"),
        Err(e) => return usage(&e),
    };
    // Before anything can be started: with a command that starts a supervisor, or is one, the option would be
    // passed over, and whoever gave it meant to look.
    if args.has("--if-running") && args.words != ["status"] {
        return usage(&format!("--if-running does not go with {}", args.words[0]));
    }
    let out = |r: &Result<Value, ApiError>, text: &dyn Fn(&Value) -> String| {
        if args.json {
            put(&format!("{}\n", answer(None, r)));
        } else {
            match r {
                Ok(v) => put(&text(v)),
                Err(e) => eprintln!("dojo-runner: {} ({})", e.message, e.code.word()),
            }
        }
        i32::from(r.is_err())
    };
    // A client and supervisor with this environment meet here. No directories are created.
    if args.words == ["where"] {
        if let Err(e) = args.only(&[]) {
            return usage(&e);
        }
        let paths = Paths::from_env()
            .map_err(|e| ApiError::new(Code::Internal, e))
            .map(|p| json!({"runner": p.runner.to_string_lossy(), "run": p.run.to_string_lossy(), "socket": p.socket().to_string_lossy()}));
        return out(&paths, &|v| {
            format!(
                "runner {}\nrun {}\nsocket {}\n",
                v["runner"].as_str().unwrap(),
                v["run"].as_str().unwrap(),
                v["socket"].as_str().unwrap()
            )
        });
    }
    // This computer's memory, read here and now: no supervisor is asked or started, and nothing is written. The
    // app's Runner tab asks this when no supervisor runs, so its memory bars have something to show.
    if args.words == ["machine"] {
        if let Err(e) = args.only(&[]) {
            return usage(&e);
        }
        let view = crate::telemetry::machine_once(&crate::telemetry::HostProbe::real(), MACHINE_DRIVER_TIMEOUT);
        return out(&Ok(json!({ "machine": view })), &|v| crate::telemetry::describe_machine(&v["machine"]));
    }
    let paths = Paths::from_env();
    if args.words == ["supervise"] {
        return match paths.and_then(supervise) {
            Ok(()) => 0,
            Err(e) => {
                eprintln!("dojo-runner supervise: {e}");
                1
            }
        };
    }
    let ensure = args.words == ["ensure"];
    let ask = if ensure { None } else { Some(request(&args)) };
    let ask = match ask.transpose() {
        Ok(a) => a,
        Err(e) => return usage(&e),
    };
    // None is started only to be ended, and none for whoever only looks: the app's tab asks this way, and a
    // look that started a supervisor would make folders and locks where nobody had asked for any.
    let ends = matches!(ask, Some(("supervisor.shutdown", ..)));
    let looks = matches!(ask, Some(("status", ..))) && args.has("--if-running");
    let none_runs = || out(&Ok(if looks { json!({"supervisor": null}) } else { json!({}) }), &|_| "no supervisor runs\n".into());
    let found = paths.clone().and_then(|p| {
        if ends || looks {
            return Client::find(&p);
        }
        let program = std::env::current_exe().map_err(|e| e.to_string())?;
        Client::ensure(&p, &program).map(Some)
    });
    let mut client = match found {
        Ok(Some(c)) => c,
        Ok(None) => return none_runs(),
        Err(e) => {
            out(&Err(ApiError::new(Code::Internal, e)), &|_| String::new());
            return 3;
        }
    };
    let Some((op, mut params, wait)) = ask else {
        let socket = paths.map(|p| p.socket().to_string_lossy().into_owned()).unwrap_or_default();
        return out(&Ok(json!({"socket": socket, "protocol": PROTOCOL})), &|v| format!("{}\n", v["socket"].as_str().unwrap_or("")));
    };
    // A copy can carry the revision of the profile it came from. Creation still uses
    // compare-and-set, so another writer creating the same profile wins cleanly.
    if op == "profile.save"
        && !params["base_revision"].is_null()
        && let Ok(Err(e)) = client.ask("profile.get", json!({"profile_id":params["profile"]["profile_id"]}))
        && e.code == Code::NotFound
    {
        params["base_revision"] = Value::Null;
    }
    let mut asked = client.ask(op, params);
    // A look that found a supervisor says where it listens: the app's Runner tab watches its readings there, on a
    // socket that a supervisor which has ended leaves nobody to answer, so that nothing can start one.
    if looks
        && let Ok(Ok(v)) = &mut asked
        && let (Some(o), Ok(p)) = (v.as_object_mut(), &paths)
    {
        o.insert("socket".into(), json!(p.socket().to_string_lossy()));
    }
    if wait && let Ok(Ok(v)) = &asked {
        let id = v["operation_id"].clone();
        asked = client.ask("operation.get", json!({"operation_id": id, "wait": true}));
        // An operation that failed is this command's failure, with the whole operation beside the reason.
        if let Ok(Ok(v)) = &asked
            && let Ok(e) = serde_json::from_value::<ApiError>(v["error"].clone())
        {
            asked = Ok(Err(e.with("operation", v.clone())));
        }
    }
    let streams = op == "watch" || (op == "instance.logs" && args.has("--follow"));
    let follow_events_only = args.words.first().map(String::as_str) == Some("events") && args.has("--follow");
    match asked {
        Ok(Ok(first)) if streams => {
            if args.json || !follow_events_only {
                out(&Ok(first.clone()), &|v| describe(op, v));
            }
            let target_filter: Option<(Option<String>, Option<String>)> = if follow_events_only {
                let wanted_name = args.words.get(1).map(String::as_str);
                let wanted_ep = args.value("--endpoint");
                if let Some(ep) = wanted_ep {
                    let ep_id = first["endpoints"]
                        .as_array()
                        .and_then(|arr| arr.iter().find(|e| e["endpoint_id"].as_str() == Some(ep) || e["name"].as_str() == Some(ep)))
                        .and_then(|e| e["endpoint_id"].as_str().map(str::to_string))
                        .unwrap_or_else(|| ep.to_string());
                    Some((None, Some(ep_id)))
                } else if let Some(nm) = wanted_name {
                    let inst_id = first["instances"]
                        .as_array()
                        .and_then(|arr| arr.iter().find(|i| i["instance_id"].as_str() == Some(nm) || i["name"].as_str() == Some(nm)))
                        .and_then(|i| i["instance_id"].as_str().map(str::to_string));
                    let ep_id = if inst_id.is_none() {
                        first["endpoints"]
                            .as_array()
                            .and_then(|arr| arr.iter().find(|e| e["endpoint_id"].as_str() == Some(nm) || e["name"].as_str() == Some(nm)))
                            .and_then(|e| e["endpoint_id"].as_str().map(str::to_string))
                    } else {
                        None
                    };
                    Some((inst_id.or_else(|| Some(nm.to_string())), ep_id))
                } else {
                    None
                }
            } else {
                None
            };
            let ended = client.follow(|mut v| {
                // Ring-buffer eviction is bookkeeping for watch clients, not a new event.
                if follow_events_only && v["event"] != "event" {
                    return true;
                }
                if let Some((ref want_inst, ref want_ep)) = target_filter
                    && v["event"] == "event"
                {
                    let matches_inst = want_inst.as_deref().is_some_and(|id| v["data"]["instance_id"].as_str() == Some(id));
                    let matches_ep = want_ep.as_deref().is_some_and(|id| v["data"]["endpoint_id"].as_str() == Some(id));
                    if !matches_inst && !matches_ep {
                        return true;
                    }
                }
                if args.json {
                    v["id"] = Value::Null;
                    put(&format!("{v}\n"));
                } else {
                    put(&describe_event(&v));
                }
                true
            });
            // The supervisor ended, or what was followed is gone. Both were said, or are no fault.
            i32::from(ended.is_err())
        }
        Ok(r) => out(&r, &|v| describe(op, v)),
        Err(e) => {
            out(&Err(ApiError::internal("the supervisor", e)), &|_| String::new());
            3
        }
    }
}

fn word(v: &Value) -> String {
    match v {
        Value::Null => "-".to_string(),
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

fn log_lines(v: &Value) -> String {
    v["lines"].as_array().into_iter().flatten().map(|l| format!("{}\n", word(l))).collect()
}

fn operation(v: &Value) -> String {
    let mut t = format!("{} {} {}", word(&v["kind"]), word(&v["phase"]), word(&v["operation_id"]));
    if let Some(done) = v["progress"]["done_bytes"].as_u64() {
        t += &format!(
            ", {} of {} MB",
            done / 1_000_000,
            v["progress"]["total_bytes"].as_u64().map_or("?".into(), |n| (n / 1_000_000).to_string())
        );
    }
    if let Some(waiting) = v["waiting_for"].as_array().filter(|w| !w.is_empty()) {
        let names: Vec<_> = waiting.iter().map(word).collect();
        t += &format!(", waiting for {}", names.join(", "));
    }
    if let Some(m) = v["error"]["message"].as_str() {
        t += &format!(": {m}");
    }
    // A pull that is done says how its bytes were checked. Size only is no check of the bytes.
    match v["result"]["check"].as_str() {
        Some("sha256") => t += &format!(": {}, every part agrees with the Hub's digest", word(&v["result"]["path"])),
        Some("size_only") => {
            t +=
                &format!(": {}, NOT VERIFIED: the Hub has no digest for a part, and only its size was compared", word(&v["result"]["path"]))
        }
        _ => {}
    }
    t + "\n"
}

fn describe_event(e: &Value) -> String {
    let v = &e["data"];
    match e["event"].as_str().unwrap_or_default() {
        "log" => log_lines(v),
        "role" => describe("role.list", v),
        "operation" => operation(v),
        "instance" => describe("", &json!({"instances": [v]})),
        "endpoint" => describe("", &json!({"endpoints": [v]})),
        "telemetry" => crate::telemetry::describe_telemetry_item(v),
        "turn" => crate::telemetry::describe_turn_item(v),
        "event" => crate::telemetry::describe_event_item(v),
        "machine" => crate::telemetry::describe_machine(v),
        "removed" => format!("{} {} is gone\n", word(&v["object"]), word(&v["id"])),
        _ => String::new(),
    }
}

fn describe(op: &str, v: &Value) -> String {
    let checks = |v: &Value| match v["binary_checks"].as_array().map(Vec::as_slice) {
        Some([]) | None => "not installed by Dojo".to_string(),
        Some(all) => format!("checked: {}", all.iter().map(word).collect::<Vec<_>>().join(", ")),
    };
    match op {
        op if op.starts_with("profile.") || op.starts_with("role.") => {
            return format!("{}\n", serde_json::to_string_pretty(v).unwrap_or_default());
        }
        "inventory.list" => return crate::fit::describe_inventory(v),
        "fit.check" => return crate::fit::describe_fit(v),
        "telemetry.get" => return crate::telemetry::describe_telemetry(v),
        "turn.list" => return crate::telemetry::describe_turns(v),
        "event.list" => return crate::telemetry::describe_events(v),
        "instance.logs" => return log_lines(v),
        "version.check" => {
            let have = if v["installed"] == json!(true) { "installed" } else { "not installed" };
            return format!("{} ({have}), {}\n", word(&v["version"]), word(&v["url"]));
        }
        "version.list" | "version.select" => {
            let mut t: String =
                v["versions"].as_array().into_iter().flatten().map(|i| format!("{:<10} {}\n", word(&i["version"]), checks(i))).collect();
            t += &format!("selected: {}\n", v["selected"].as_str().unwrap_or("newest"));
            let e = &v["earlier"];
            let next = match v["next_start"].as_str() {
                Some(binary) => binary.to_string(),
                None if e["usable"] == json!(true) => format!(
                    "the earlier Runner {} at {}, copied into the versions first, by its built-in digest",
                    word(&e["version"]),
                    word(&e["path"])
                ),
                None => v["error"]["message"].as_str().unwrap_or("-").to_string(),
            };
            t += &format!("the next start uses: {next}\n");
            return t;
        }
        _ => {}
    }
    let mut t = String::new();
    if v["supervisor"]["warnings"].as_array().is_some_and(|w| w.contains(&json!("home_on_network"))) {
        t += "warning: ~/.dojo is on a network file system. Do not run Dojo for this account on two machines at once\n";
    }
    match v["local_override"]["state"].as_str() {
        Some("active") => t += "Primary: local override active\n",
        Some("invalid") => t += "Primary: local override invalid. Check the local file before starting.\n",
        Some("saved") => t += "Primary: local override off\n",
        _ => {}
    }
    for i in v["instances"].as_array().into_iter().flatten() {
        let paused = !i["pause"].is_null();
        let state = if paused && i["state"] == json!("stopped") { "PAUSED".to_string() } else { word(&i["state"]).to_uppercase() };
        t += &format!(
            "{:<16} {:<9} {:<28} {:<24} {}\n",
            word(&i["name"]),
            state,
            word(&i["resident_model"]),
            word(&i["url_here"]),
            word(&i["runner_version"])
        );
        if i["override"].is_object() {
            t += "                 started with a local override\n";
        }
        if let Some(since) = i["pause"]["since"].as_str() {
            match i["pause"]["release"]["message"].as_str() {
                Some(m) => t += &format!("                 paused since {since}: {m}\n"),
                None => t += &format!("                 paused since {since}\n"),
            }
        }
        if let Some(m) = i["failure"]["message"].as_str() {
            t += &format!("                 {m} ({})\n", word(&i["failure"]["code"]));
        }
        if let Some(why) = i["owner_change"]["reason"].as_str() {
            let (from, by, at) = (word(&i["owner_change"]["from"]), word(&i["started_by"]), word(&i["owner_change"]["at"]));
            t += &format!("                 its owner was {from} and is {by} since {at}: {why}\n");
        }
        for w in i["warnings"].as_array().into_iter().flatten() {
            t += &format!("                 warning: {}\n", word(w));
        }
    }
    for e in v["endpoints"].as_array().into_iter().flatten() {
        let state = if e["reachable"] == json!(true) { "ANSWERS" } else { "SILENT" };
        t += &format!(
            "{:<16} {:<9} {:<28} {:<24} not managed by Dojo\n",
            word(&e["name"]),
            state,
            word(&e["resident_model"]),
            word(&e["url"])
        );
    }
    if t.is_empty() {
        t = match op {
            "status" | "instance.list" => "nothing is managed or attached\n".into(),
            "watch" => String::new(),
            _ if v["phase"].is_string() => operation(v),
            _ => "done\n".into(),
        };
    }
    t
}

fn supervise(paths: Paths) -> Result<(), String> {
    // Away from the terminal it was started in: its Ctrl-C is not for the Runners.
    let _ = nix::unistd::setsid();
    paths.prepare()?;
    let Some(only) = server::only_one(&paths).map_err(|e| format!("{}: {e}", paths.lock().display()))? else {
        return Ok(());
    };
    // What is wrong with this start is what a client wants to read, not what was wrong with an earlier one.
    // Only a file of its own: through a link this would empty another file.
    let _ = open_own(&paths.run.join("supervisor.err"), Open::Write).and_then(|f| f.set_len(0));
    // Handlers, and not a blocked mask with one thread that waits: a child inherits the mask, and a Runner
    // that has SIGTERM blocked cannot be asked to stop.
    let mut ends = signal_hook::iterator::Signals::new([SIGTERM, SIGINT, SIGHUP]).map_err(|e| e.to_string())?;
    let program = std::env::current_exe().map_err(|e| e.to_string())?;
    let sup = Supervisor::new(paths.clone(), program, Limits::default(), Outside::real());
    let ending = sup.clone();
    std::thread::spawn(move || {
        // Asked to end, by a logout for instance, it stops its Runners as a stop does. They would end with it
        // in any case, and cut their turns off without a word.
        if ends.forever().next().is_some() {
            let _ = ending.shutdown(true);
            ending.end();
        }
    });
    server::serve(sup, &paths, only).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pulls_text_says_how_its_bytes_were_checked() {
        let pull =
            |check: &str| json!({"kind": "pull", "phase": "done", "operation_id": "op-1", "result": {"check": check, "path": "/c/m.gguf"}});
        assert_eq!(super::operation(&pull("sha256")), "pull done op-1: /c/m.gguf, every part agrees with the Hub's digest\n");
        let weak = super::operation(&pull("size_only"));
        assert!(weak.contains("NOT VERIFIED") && !weak.contains("agrees"), "{weak}");
    }

    #[test]
    fn fit_asks_of_a_model_with_its_settings_or_of_a_profile_never_both() {
        let parse = |w: &[&str]| super::Args::parse(w.iter().copied().map(String::from)).and_then(|a| super::request(&a));
        let full = parse(&["fit", "o/m:Q4_K_M", "-c", "8192", "--kv", "q8", "--slots", "2"]).unwrap();
        assert_eq!(full, ("fit.check", json!({"model": "o/m:Q4_K_M", "context": 8192, "kv": "q8", "slots": 2}), false));
        assert_eq!(parse(&["fit", "o/m", "-c", "auto"]).unwrap().1, json!({"model": "o/m", "context": "auto"}));
        assert_eq!(parse(&["fit", "o/m"]).unwrap().1, json!({"model": "o/m"}));
        assert_eq!(parse(&["fit", "--profile", "p"]).unwrap().1, json!({"profile_id": "p"}));
        let rev = "0123456789abcdef0123456789abcdef01234567";
        assert_eq!(
            parse(&["pull", "o/m:Q4", "--revision", rev]).unwrap(),
            ("model.pull", json!({"model": "o/m:Q4", "revision": rev}), true)
        );
        assert!(!parse(&["pull", "o/m:Q4", "--revision", rev, "--no-wait"]).unwrap().2);
        for bad in [&["pull", "o/m"][..], &["pull", "o/m", "--revision", rev, "-c", "8"], &["pull"]] {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
        for bad in [
            &["fit", "o/m", "--profile", "p"][..],
            &["fit", "--profile", "p", "-c", "8"],
            &["fit", "o/m", "-c", "many"],
            &["fit"],
            &["fit", "a", "b"],
        ] {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn a_role_switch_names_its_profile_and_what_was_seen() {
        let parse = |w: &[&str]| super::Args::parse(w.iter().copied().map(String::from)).and_then(|a| super::request(&a));
        let full = parse(&[
            "role",
            "switch",
            "primary",
            "--profile",
            "big",
            "--revision",
            "3",
            "--instance",
            "i-1",
            "--profile-revision",
            "2",
            "--started-at",
            "2026-12-18T15:00:00.000Z",
        ])
        .unwrap();
        let asked = json!({"role": "primary", "profile_id": "big", "base_revision": 3, "instance_id": "i-1", "profile_revision": 2,
            "previous_started_at": "2026-12-18T15:00:00.000Z"});
        assert_eq!(full, ("role.switch", asked, true));
        assert!(!parse(&["role", "switch", "helper", "--profile", "p", "--no-wait"]).unwrap().2);
        for bad in [&["role", "switch", "primary"][..], &["role", "switch", "primary", "--profile", "p", "--endpoint", "e"]] {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn a_start_may_say_it_is_for_primary_and_the_override_is_turned_by_its_own_words() {
        let parse = |w: &[&str]| super::Args::parse(w.iter().copied().map(String::from)).and_then(|a| super::request(&a));
        assert_eq!(
            parse(&["start", "p", "--role", "primary"]).unwrap().1,
            json!({"name": "p", "profile": null, "port": null, "role": "primary"})
        );
        assert_eq!(parse(&["start", "p"]).unwrap().1, json!({"name": "p", "profile": null, "port": null}));
        assert_eq!(parse(&["override", "off"]).unwrap(), ("override.off", json!({}), false));
        assert_eq!(parse(&["override", "on"]).unwrap(), ("override.on", json!({}), false));
        for bad in
            [&["override"][..], &["override", "toggle"], &["override", "on", "--role", "primary"], &["stop", "p", "--role", "primary"]]
        {
            assert!(parse(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn resume_accepts_explicit_fit_override_and_other_commands_reject_it() {
        let plain = super::Args::parse(["resume", "local"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(plain, ("instance.resume", json!({"instance_id": "local", "force": false}), true));
        let forced =
            super::Args::parse(["resume", "local", "--force"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(forced, ("instance.resume", json!({"instance_id": "local", "force": true}), true));
        for other in [&["pause", "local", "--force"][..], &["start", "local", "--force"]] {
            let parsed = super::Args::parse(other.iter().copied().map(String::from));
            assert!(parsed.and_then(|a| super::request(&a)).is_err(), "{other:?}");
        }
    }

    #[test]
    fn top_parses_all_named_and_endpoint_forms_and_renders_fixture() {
        let all = super::Args::parse(["top"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(all, ("telemetry.get", json!({}), false));
        let named = super::Args::parse(["top", "primary-coder"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(named, ("telemetry.get", json!({"instance_id": "primary-coder"}), false));
        let ep =
            super::Args::parse(["top", "--endpoint", "attached"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(ep, ("telemetry.get", json!({"endpoint_id": "attached"}), false));

        let fixture: Value = serde_json::from_str(include_str!("../tests/contract/telemetry.json")).unwrap();
        let text = describe("telemetry.get", &fixture);
        assert!(text.contains("primary-coder") && text.contains("Reading the prompt: 8,200 of 41,200 tokens"), "{text}");
        assert!(text.contains("VRAM (Live)") && text.contains("Host RAM (Live)") && text.contains("Model file:"), "{text}");
    }

    #[test]
    fn turns_and_events_parse_limits_follow_and_render_fixtures() {
        let t_all = super::Args::parse(["turns"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(t_all, ("turn.list", json!({}), false));
        let t_named = super::Args::parse(["turns", "primary-coder", "--limit", "5"].into_iter().map(String::from))
            .and_then(|a| super::request(&a))
            .unwrap();
        assert_eq!(t_named, ("turn.list", json!({"instance_id": "primary-coder", "limit": 5}), false));

        let e_named = super::Args::parse(["events", "primary-coder", "--limit", "10"].into_iter().map(String::from))
            .and_then(|a| super::request(&a))
            .unwrap();
        assert_eq!(e_named, ("event.list", json!({"instance_id": "primary-coder", "limit": 10}), false));

        let e_follow = super::Args::parse(["events", "--follow"].into_iter().map(String::from)).and_then(|a| super::request(&a)).unwrap();
        assert_eq!(e_follow, ("watch", json!({"topics": ["event"]}), false));

        let bad = super::Args::parse(["events", "--follow", "--limit", "5"].into_iter().map(String::from)).and_then(|a| super::request(&a));
        assert!(bad.is_err());

        let turns_fix: Value = serde_json::from_str(include_str!("../tests/contract/turns.json")).unwrap();
        let turns_txt = describe("turn.list", &turns_fix);
        assert!(turns_txt.contains("deshi-1") && turns_txt.contains("92% reused") && turns_txt.contains("31.0 tok/s"), "{turns_txt}");

        let events_fix: Value = serde_json::from_str(include_str!("../tests/contract/events.json")).unwrap();
        let events_txt = describe("event.list", &events_fix);
        assert!(
            events_txt.contains("document_closed") && events_txt.contains("low_confidence") && events_txt.contains("budget_closed"),
            "{events_txt}"
        );
    }

    #[test]
    fn the_version_list_says_what_becomes_of_the_earlier_runner() {
        let mut v = json!({"versions": [], "selected": null, "next_start": null, "error": null,
            "earlier": {"path": "/home/me/.dojo/runner/runner", "version": "1.26.0", "usable": true, "reason": null}});
        let text = describe("version.list", &v);
        assert!(text.contains("the next start uses: the earlier Runner 1.26.0 at /home/me/.dojo/runner/runner, copied"), "{text}");
        assert!(!text.contains("no Runner is installed"), "{text}");
        v["earlier"] = json!({"path": "/home/me/.dojo/runner/runner", "version": null, "usable": false, "reason": "it is a link"});
        v["error"] = json!({"message": "no Runner is installed. Install one. it is a link"});
        let text = describe("version.list", &v);
        assert_eq!(text.matches("next start").count(), 1, "{text}");
        assert!(text.contains("the next start uses: no Runner is installed. Install one. it is a link"), "{text}");
        v = json!({"versions": [], "selected": "path", "next_start": "/usr/bin/runner", "error": null, "earlier": null});
        assert!(!describe("version.list", &v).contains("earlier"));
    }

    #[test]
    fn override_status_distinguishes_the_current_file_from_an_older_start() {
        let mut status = json!({"local_override":{"state":"active"}, "instances":[{"name":"old", "override":{"file":"local.gguf"}}]});
        assert!(describe("status", &status).contains("Primary: local override active"));
        status["local_override"]["state"] = json!("saved");
        let text = describe("status", &status);
        assert!(text.contains("local override off") && text.contains("started with a local override"), "{text}");
        status["local_override"]["state"] = json!("invalid");
        assert!(describe("status", &status).contains("Primary: local override invalid"));
    }

    #[test]
    fn the_list_says_why_an_instance_has_another_owner() {
        let status: Value = serde_json::from_str(include_str!("../tests/contract/status.json")).unwrap();
        let t = describe("status", &status);
        let line = "its owner was desktop and is cli since 2026-12-15T22:06:00.000Z: the app that started it is gone\n";
        assert_eq!(t.matches("its owner was").count(), 1, "{t}");
        assert!(t.contains(line), "{t}");
    }
}
