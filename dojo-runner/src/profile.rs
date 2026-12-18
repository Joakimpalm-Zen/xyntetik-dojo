//! The profile an instance is started with, read from
//! `~/.dojo/runner-control/profiles/<id>.json`, and Runner's arguments for it.
//!
//! This first increment reads the whole schema and starts only what it can do right: a model file on this
//! machine, the context as a number or Runner's default, the KV format, slots, idle unload and the GPU
//! switch. A profile that asks for more is refused by the name of the field. Nothing is left out in silence.
use crate::contract::{ApiError, Code};
use crate::setup::{Open, open_own};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

pub const PROFILE_SCHEMA: &str = "dojo.runner.profile.v1";

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Profile {
    schema: String,
    pub profile_id: String,
    #[serde(default, rename = "name")]
    _name: Option<String>,
    #[serde(default)]
    pub revision: u64,
    model: Model,
    #[serde(default)]
    server: Server,
    #[serde(default)]
    request_defaults: Map<String, Value>,
    #[serde(default)]
    limits: Map<String, Value>,
    #[serde(default)]
    trust: Map<String, Value>,
    #[serde(default)]
    pub min_runner: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Model {
    #[serde(default, rename = "source")]
    _source: Option<String>,
    #[serde(default, rename = "repo")]
    _repo: Option<String>,
    #[serde(default, rename = "tag")]
    _tag: Option<String>,
    #[serde(default)]
    path: Option<PathBuf>,
    #[serde(default)]
    sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct Server {
    #[serde(default)]
    context: Option<Context>,
    #[serde(default)]
    kv: Option<String>,
    #[serde(default)]
    slots: Option<u32>,
    #[serde(default)]
    idle_unload_s: Option<u32>,
    #[serde(default)]
    gpu: Option<Gpu>,
    #[serde(default)]
    cpu_moe: Value,
    #[serde(default)]
    lora: Value,
    #[serde(default)]
    adapters: Value,
    #[serde(default)]
    draft: Value,
    #[serde(default)]
    reasoning: Value,
    #[serde(default)]
    inkling2_cuda: Value,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Context {
    mode: String,
    #[serde(default)]
    tokens: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Gpu {
    mode: String,
    #[serde(default)]
    layers: Option<u32>,
}

/// What a profile says when it leaves these as Runner has them. Everywhere else `false` and 0 ask for something,
/// as a `temperature` of 0 does.
const FALSE: [&str; 3] = ["server.reasoning.loop_guard", "server.inkling2_cuda", "trust.require_signed"];
const ZERO: &str = "limits.vram_priority";

/// Null, empty, or the default: nothing was asked for.
fn unset(field: &str, v: &Value) -> bool {
    match v {
        Value::Null => true,
        Value::String(s) => s.is_empty(),
        Value::Array(a) => a.is_empty(),
        Value::Object(o) => o.iter().all(|(k, v)| unset(&format!("{field}.{k}"), v)),
        Value::Bool(b) => !b && FALSE.contains(&field),
        Value::Number(n) => n.as_u64() == Some(0) && field == ZERO,
    }
}

fn invalid(field: &str, why: impl std::fmt::Display) -> ApiError {
    ApiError::new(Code::ProfileInvalid, format!("{field}: {why}")).with("field", field)
}

/// A word that is safe as a file name and on a command line.
pub fn plain_name(s: &str) -> bool {
    (1..=64).contains(&s.len()) && !s.starts_with(['-', '.']) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

impl Profile {
    pub fn load(folder: &Path, id: &str) -> Result<Self, ApiError> {
        Self::parse(id, &Self::read(folder, id)?)
    }
    pub fn is_cpu_only(&self) -> bool {
        self.server.gpu.as_ref().is_some_and(|g| g.mode == "off")
    }
    pub(crate) fn document(folder: &Path, id: &str) -> Result<(Self, Value), ApiError> {
        let text = Self::read(folder, id)?;
        // Validate the typed document before converting to a map. A map loses duplicate fields.
        let profile = Self::parse(id, &text)?;
        let doc = serde_json::from_str(&text).map_err(|e| invalid("profile", e))?;
        Ok((profile, doc))
    }
    fn read(folder: &Path, id: &str) -> Result<String, ApiError> {
        if !plain_name(id) {
            return Err(ApiError::new(Code::InvalidRequest, "a profile's name has letters, digits, '-', '_' and '.', at most 64"));
        }
        let path = folder.join(format!("{id}.json"));
        // This read can be made while the supervisor owns the state lock.
        // Never follow a link, wait on a pipe or read an unbounded file here.
        let text = (|| -> std::io::Result<String> {
            let dir = folder.symlink_metadata()?;
            if !dir.is_dir() || dir.uid() != nix::unistd::geteuid().as_raw() {
                return Err(std::io::Error::other("expected your own profiles directory"));
            }
            let mut text = String::new();
            open_own(&path, Open::Look)?.take(crate::limits::LINE_MAX as u64 + 1).read_to_string(&mut text)?;
            Ok(text)
        })()
        .map_err(|e| match e.kind() {
            std::io::ErrorKind::NotFound => ApiError::new(Code::NotFound, format!("no profile {id}")).with("profile", id),
            _ => ApiError::internal(&format!("the profile {id}"), e),
        })?;
        if text.len() > crate::limits::LINE_MAX {
            return Err(invalid("profile", "exceeds the request size limit"));
        }
        Ok(text)
    }
    pub(crate) fn parse(id: &str, text: &str) -> Result<Self, ApiError> {
        let p: Profile = serde_json::from_str(text).map_err(|e| invalid("profile", e))?;
        if p.profile_id != id {
            return Err(invalid("profile_id", format!("is {} in the file {id}.json", p.profile_id)));
        }
        p.check()?;
        Ok(p)
    }

    fn check(&self) -> Result<(), ApiError> {
        if self.schema != PROFILE_SCHEMA {
            return Err(invalid("schema", format!("is not {PROFILE_SCHEMA}")));
        }
        let later = "is not supported by this version yet";
        match &self.model.path {
            None => return Err(invalid("model.path", "is not set, and fetching a model is not supported by this version yet")),
            Some(p) if !p.is_absolute() => return Err(invalid("model.path", "must be an absolute path")),
            // Runner reads "a=b" after -m as "serve b under the name a", in any part of the path.
            Some(p) if p.as_os_str().as_encoded_bytes().contains(&b'=') => {
                return Err(invalid("model.path", "has a '=', which Runner takes for its NAME=PATH form. Rename it or link to it"));
            }
            Some(_) => {}
        }
        // A digest that nobody compares would be a promise that is not kept.
        if self.model.sha256.is_some() {
            return Err(invalid("model.sha256", later));
        }
        let s = &self.server;
        for (field, value) in [
            ("server.cpu_moe", &s.cpu_moe),
            ("server.lora", &s.lora),
            ("server.adapters", &s.adapters),
            ("server.draft", &s.draft),
            ("server.reasoning", &s.reasoning),
            ("server.inkling2_cuda", &s.inkling2_cuda),
        ] {
            if !unset(field, value) {
                return Err(invalid(field, later));
            }
        }
        for (group, map) in [("request_defaults", &self.request_defaults), ("limits", &self.limits), ("trust", &self.trust)] {
            if let Some((key, _)) = map.iter().find(|(k, v)| !unset(&format!("{group}.{k}"), v)) {
                return Err(invalid(&format!("{group}.{key}"), later));
            }
        }
        match s.context.as_ref().map(|c| (c.mode.as_str(), c.tokens)) {
            None | Some(("fixed", Some(1..))) => {}
            Some(("auto", _)) => return Err(invalid("server.context", format!("mode auto {later}"))),
            Some(_) => return Err(invalid("server.context", "must be {\"mode\":\"fixed\",\"tokens\":N}")),
        }
        if let Some(kv) = &s.kv
            && !["auto", "f16", "q8", "k8v4", "fp4"].contains(&kv.as_str())
        {
            return Err(invalid("server.kv", "must be auto, f16, q8, k8v4 or fp4"));
        }
        if s.slots == Some(0) {
            return Err(invalid("server.slots", "must be at least 1"));
        }
        if s.idle_unload_s.is_some() && s.slots.unwrap_or(1) > 1 {
            return Err(invalid("server.idle_unload_s", "works with one slot only"));
        }
        match s.gpu.as_ref().map(|g| (g.mode.as_str(), g.layers)) {
            None | Some(("auto" | "off", None)) | Some(("layers", Some(_))) => Ok(()),
            Some(_) => Err(invalid("server.gpu", "must have the mode auto, off, or layers with a number in layers")),
        }
    }

    pub fn model_path(&self) -> &Path {
        self.model.path.as_deref().unwrap_or(Path::new(""))
    }

    /// Runner's arguments. The four the supervisor owns come first and are not fields of a profile.
    pub fn arguments(&self, port: u16, parent: u32) -> Vec<std::ffi::OsString> {
        let mut a: Vec<std::ffi::OsString> =
            vec!["--serve".into(), "--port".into(), port.to_string().into(), "--parent-pid".into(), parent.to_string().into()];
        a.extend(self.model_arguments());
        a
    }
    pub(crate) fn model_arguments(&self) -> Vec<std::ffi::OsString> {
        self.placement_arguments(true)
    }

    pub(crate) fn fit_arguments(&self) -> Vec<std::ffi::OsString> {
        self.placement_arguments(false)
    }

    // Runner selects the cache format when --kv is omitted. Only serving accepts --ttl.
    fn placement_arguments(&self, serve: bool) -> Vec<std::ffi::OsString> {
        let mut a = if serve { Vec::new() } else { vec!["--info".into(), "fit".into(), "--format".into(), "json".into()] };
        a.push("-m".into());
        a.push(self.model_path().into());
        let mut flag = |name: &str, value: Option<String>| {
            if let Some(v) = value {
                a.push(name.into());
                a.push(v.into());
            }
        };
        let s = &self.server;
        flag("-c", s.context.as_ref().and_then(|c| c.tokens).map(|n| n.to_string()));
        flag("--kv", s.kv.as_deref().filter(|k| *k != "auto").map(str::to_owned));
        flag("--parallel", s.slots.filter(|n| *n > 1).map(|n| n.to_string()));
        if serve {
            flag("--ttl", s.idle_unload_s.map(|n| n.to_string()));
        }
        flag("--gpu", s.gpu.as_ref().map(|g| g.layers.map_or_else(|| g.mode.clone(), |n| n.to_string())));
        a
    }

    pub(crate) fn fit_question(&self) -> Value {
        let s = &self.server;
        json!({
            "profile_id": self.profile_id,
            "revision": self.revision,
            "model_path": self.model_path(),
            "context": s.context.as_ref().and_then(|c| c.tokens),
            "kv": s.kv,
            "slots": s.slots.unwrap_or(1),
            "gpu": s.gpu.as_ref().map(|g| g.layers.map_or_else(|| json!(g.mode), |n| json!(n))),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn fit_and_serve_agree_on_automatic_and_explicit_cache_formats() {
        for kv in ["auto", "k8v4"] {
            let text = json!({"schema":PROFILE_SCHEMA,"profile_id":"p","model":{"path":"/example.gguf"},
                              "server":{"kv":kv,"idle_unload_s":30}})
            .to_string();
            let p = Profile::parse("p", &text).unwrap();
            let mut expected = vec!["-m", "/example.gguf"];
            if kv != "auto" {
                expected.extend(["--kv", kv]);
            }
            assert_eq!(p.fit_arguments()[4..], expected);
            expected.extend(["--ttl", "30"]);
            assert_eq!(p.model_arguments(), expected);
        }
    }

    #[test]
    fn only_a_bounded_private_profile_can_start_a_server() {
        let home = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let file = other.path().join("p.json");
        let text = json!({"schema":PROFILE_SCHEMA,"profile_id":"p","model":{"path":"/example.gguf"}}).to_string();
        std::fs::write(&file, &text).unwrap();
        let folder = home.path().join("profiles");
        std::os::unix::fs::symlink(other.path(), &folder).unwrap();
        assert!(Profile::load(&folder, "p").is_err());
        std::fs::remove_file(&folder).unwrap();
        std::fs::create_dir(&folder).unwrap();
        let profile = folder.join("p.json");
        std::os::unix::fs::symlink(&file, &profile).unwrap();
        assert!(Profile::load(&folder, "p").is_err());
        std::fs::remove_file(&profile).unwrap();
        std::fs::hard_link(&file, &profile).unwrap();
        assert!(Profile::load(&folder, "p").is_err());
        std::fs::remove_file(&profile).unwrap();
        std::fs::write(&profile, format!("{}{}", text, " ".repeat(crate::limits::LINE_MAX))).unwrap();
        assert!(Profile::load(&folder, "p").is_err());
        std::fs::write(&profile, text.replacen('{', r#"{"profile_id":"other","#, 1)).unwrap();
        assert!(Profile::load(&folder, "p").is_err());
        std::fs::remove_file(&profile).unwrap();
        nix::unistd::mkfifo(&profile, nix::sys::stat::Mode::S_IRUSR).unwrap();
        assert!(Profile::load(&folder, "p").is_err());
        std::fs::remove_file(&profile).unwrap();
        std::fs::write(&profile, &text).unwrap();
        assert!(Profile::load(&folder, "p").is_ok());
    }

    fn load(v: Value) -> Result<Profile, ApiError> {
        let d = tempfile::tempdir().unwrap();
        std::fs::write(d.path().join("p.json"), v.to_string()).unwrap();
        Profile::load(d.path(), "p")
    }
    fn with(key: &str, value: Value) -> Value {
        let mut v = json!({"schema": PROFILE_SCHEMA, "profile_id": "p", "model": {"path": "/m/a.gguf"}, "server": {}});
        match key.split_once('.') {
            Some((group, field)) => v[group][field] = value,
            None => v[key] = value,
        }
        v
    }

    #[test]
    fn the_arguments_follow_the_profile() {
        let p = load(with(
            "server",
            json!({"context": {"mode": "fixed", "tokens": 8192}, "kv": "q8", "slots": 2, "gpu": {"mode": "layers", "layers": 12}}),
        ))
        .unwrap();
        assert_eq!(
            p.arguments(18200, 42),
            [
                "--serve",
                "--port",
                "18200",
                "--parent-pid",
                "42",
                "-m",
                "/m/a.gguf",
                "-c",
                "8192",
                "--kv",
                "q8",
                "--parallel",
                "2",
                "--gpu",
                "12"
            ]
        );
        let p = load(with("revision", json!(3))).unwrap();
        assert_eq!(p.arguments(1, 2).len(), 7, "null means that Runner's own default applies");
    }

    #[test]
    fn the_designs_own_example_is_read_and_its_unsupported_fields_named() {
        let mut v = json!({
          "schema": "dojo.runner.profile.v1", "profile_id": "p", "name": "Inkling 2 Mini Q4", "revision": 3,
          "model": {"source": "hub", "repo": "unsloth/Inkling-2-Mini-GGUF", "tag": "Q4", "path": null, "sha256": null},
          "server": {"context": {"mode": "fixed", "tokens": 32768}, "kv": "auto", "slots": 1, "idle_unload_s": null,
            "gpu": {"mode": "auto", "layers": null}, "cpu_moe": null, "lora": null, "adapters": [], "draft": null,
            "reasoning": {"budget_tokens": null, "temperature": null, "loop_guard": false}, "inkling2_cuda": true},
          "request_defaults": {"enable_thinking": null}, "limits": {"reserve_vram_pct": null, "vram_priority": 0},
          "trust": {"require_signed": false, "public_key": null, "bundle": null}, "min_runner": "1.25.0"});
        assert_eq!(load(v.clone()).unwrap_err().details["field"], "model.path");
        v["model"]["path"] = json!("/m/a.gguf");
        assert_eq!(load(v.clone()).unwrap_err().details["field"], "server.inkling2_cuda");
        v["server"]["inkling2_cuda"] = json!(false);
        load(v).unwrap();
    }

    #[test]
    fn what_cannot_be_kept_is_refused_by_name() {
        for (key, value, field) in [
            ("trust.require_signed", json!(true), "trust.require_signed"),
            ("limits.reserve_vram_pct", json!(80), "limits.reserve_vram_pct"),
            ("limits.reserve_ram_pct", json!(0), "limits.reserve_ram_pct"),
            ("request_defaults.enable_thinking", json!(false), "request_defaults.enable_thinking"),
            ("server.reasoning", json!({"temperature": 0}), "server.reasoning"),
            ("server.reasoning", json!({"budget_tokens": 0, "loop_guard": false}), "server.reasoning"),
            ("server.cpu_moe", json!(0), "server.cpu_moe"),
            ("model.sha256", json!("ab"), "model.sha256"),
            ("model.path", json!("a.gguf"), "model.path"),
            ("model.path", json!("/m/a=b.gguf"), "model.path"),
            ("server.context", json!({"mode": "auto"}), "server.context"),
            ("server.kv", json!("f32"), "server.kv"),
            ("server.extra_args", json!("-x"), "profile"),
            ("profile_id", json!("q"), "profile_id"),
        ] {
            let mut v = with("revision", json!(1));
            match key.split_once('.') {
                Some((g, f)) => {
                    if v.get(g).is_none() {
                        v[g] = json!({});
                    }
                    v[g][f] = value;
                }
                None => v[key] = value,
            }
            let e = load(v).unwrap_err();
            assert_eq!((e.code, &e.details["field"]), (Code::ProfileInvalid, &json!(field)), "{key}");
        }
        assert_eq!(Profile::load(Path::new("/nonexistent"), "p").unwrap_err().code, Code::NotFound);
        assert_eq!(Profile::load(Path::new("/nonexistent"), "../p").unwrap_err().code, Code::InvalidRequest);
    }
}
