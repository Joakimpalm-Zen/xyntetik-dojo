//! The profile an instance is started with, read from
//! `~/.dojo/runner-control/profiles/<id>.json`, and Runner's words for it.
//!
//! Every field of the schema is read and checked. Each one becomes Runner's arguments or environment, or, for
//! `request_defaults`, is handed to the harness. One that cannot be kept is refused by its name. Nothing is left
//! out in silence. The ranges are Runner's own, the same in every version from 1.25.0 to 1.26.0.
use crate::contract::{ApiError, Code};
use crate::setup::{Open, open_own};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use std::ffi::OsString;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

pub const PROFILE_SCHEMA: &str = "dojo.runner.profile.v1";

/// Model-specific switches for both fit and serving. Never accept arbitrary environment names.
pub const INKLING2_CUDA: &str = "RUNNER_INKLING2_CUDA";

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
    request_defaults: Value,
    #[serde(default)]
    limits: Value,
    #[serde(default)]
    trust: Value,
    #[serde(default)]
    pub min_runner: Option<String>,
    /// What the document asks for, read once by `check`.
    #[serde(skip)]
    set: Settings,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Model {
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    repo: Option<String>,
    #[serde(default)]
    tag: Option<String>,
    /// The revision the accepted fit read, and the files it named: what a start fetches a missing file by.
    #[serde(default)]
    revision: Option<String>,
    #[serde(default)]
    files: Option<Vec<String>>,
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
    #[serde(default)]
    qwen4_extended_context: Option<bool>,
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

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LoraDoc {
    #[serde(default)]
    path: Option<PathBuf>,
    #[serde(default)]
    scale: Option<f64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AdapterDoc {
    name: String,
    path: PathBuf,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DraftDoc {
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    path: Option<PathBuf>,
    #[serde(default)]
    k: Option<u32>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReasoningDoc {
    #[serde(default)]
    budget_tokens: Option<u32>,
    #[serde(default)]
    temperature: Option<f64>,
    #[serde(default)]
    loop_guard: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LimitsDoc {
    #[serde(default)]
    reserve_vram_pct: Option<u32>,
    #[serde(default)]
    reserve_ram_pct: Option<u32>,
    #[serde(default)]
    vram_priority: i32,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TrustDoc {
    #[serde(default)]
    require_signed: bool,
    #[serde(default)]
    public_key: Option<PathBuf>,
    #[serde(default)]
    bundle: Option<PathBuf>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RequestDefaultsDoc {
    #[serde(default)]
    enable_thinking: Option<bool>,
    #[serde(default)]
    preserve_thinking: Option<bool>,
    #[serde(default)]
    reasoning_effort: Option<String>,
    #[serde(default)]
    confirm_below: Option<f64>,
}

/// Where the expert banks of a mixture-of-experts model go: Runner's `--cpu-moe`, bare, `auto` or a count.
#[derive(Debug, Clone, PartialEq)]
pub enum CpuMoe {
    All,
    Auto,
    Layers(u32),
}

/// One draft source per run.
#[derive(Debug, Clone, PartialEq)]
pub enum DraftSource {
    Model(PathBuf),
    Mtp,
    MtpFile(PathBuf),
    Lookup,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Draft {
    pub source: DraftSource,
    pub k: Option<u32>,
}

/// What the document asks for beyond the context, the cache, the slots, idle unload and the GPU switch.
#[derive(Debug, Clone, PartialEq, Default)]
struct Settings {
    cpu_moe: Option<CpuMoe>,
    lora: Option<(PathBuf, Option<f64>)>,
    adapters: Vec<(String, PathBuf)>,
    draft: Option<Draft>,
    reasoning_budget: Option<u32>,
    reasoning_temperature: Option<f64>,
    loop_guard: bool,
    inkling2_cuda: bool,
    reserve_vram: Option<u32>,
    reserve_ram: Option<u32>,
    vram_priority: i32,
    require_signed: bool,
    public_key: Option<PathBuf>,
    bundle: Option<PathBuf>,
    request_defaults: Value,
}

/// What a profile says when it leaves these as Runner has them. Everywhere else `false` and 0 ask for something,
/// as a `temperature` of 0 does.
const FALSE: [&str; 4] = ["server.reasoning.loop_guard", "server.inkling2_cuda", "server.qwen4_extended_context", "trust.require_signed"];
const ZERO: &str = "limits.vram_priority";

/// The largest number Runner reads where it reads an `int`.
const INT_MAX: u32 = i32::MAX as u32;

/// The words `reasoning_effort` has in any of Runner's templates. Which of them a model takes is said by Runner when
/// a request names one.
const EFFORTS: [&str; 8] = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "off"];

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

/// The group read by its own fields, which refuse a name they do not know even when its value is not set. None
/// when nothing in it is set.
fn group<T: DeserializeOwned>(field: &str, v: &Value) -> Result<Option<T>, ApiError> {
    if unset(field, v) && !v.is_object() {
        return Ok(None);
    }
    let read: T = serde_json::from_value(v.clone()).map_err(|e| invalid(field, e))?;
    Ok(if unset(field, v) { None } else { Some(read) })
}

fn absolute(field: &str, p: Option<PathBuf>) -> Result<PathBuf, ApiError> {
    match p {
        Some(p) if p.is_absolute() => Ok(p),
        Some(_) => Err(invalid(field, "must be an absolute path")),
        None => Err(invalid(field, "is not set")),
    }
}

/// A word that is safe as a file name and on a command line.
pub fn plain_name(s: &str) -> bool {
    (1..=64).contains(&s.len()) && !s.starts_with(['-', '.']) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
}

/// A number as Runner reads it from a word.
fn number(f: f64) -> String {
    format!("{f}")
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
        let mut p: Profile = serde_json::from_str(text).map_err(|e| invalid("profile", e))?;
        if p.profile_id != id {
            return Err(invalid("profile_id", format!("is {} in the file {id}.json", p.profile_id)));
        }
        p.set = p.check()?;
        Ok(p)
    }

    fn check(&self) -> Result<Settings, ApiError> {
        if self.schema != PROFILE_SCHEMA {
            return Err(invalid("schema", format!("is not {PROFILE_SCHEMA}")));
        }
        if self.min_runner.as_deref().is_some_and(|s| crate::setup::parse_version(s).is_none()) {
            return Err(invalid("min_runner", "expected a version such as 1.25.0"));
        }
        match self.model.source.as_deref() {
            None | Some("" | "hub" | "local") => {}
            Some(_) => return Err(invalid("model.source", "must be hub or local")),
        }
        let m = &self.model;
        let hub = m.source.as_deref() == Some("hub");
        let revision = m.revision.as_deref().filter(|r| !r.is_empty());
        let files = m.files.as_ref().filter(|f| !f.is_empty());
        if (revision.is_some() || files.is_some()) && !hub {
            return Err(invalid("model.revision", "and model.files are for a model from the Hub, with model.source hub"));
        }
        if revision.is_some_and(|r| !crate::hub::is_revision(r)) {
            return Err(invalid("model.revision", "is the 40 hex digits of the revision that the model's fit read"));
        }
        if files.is_some_and(|f| f.len() > 256 || f.iter().any(|n| !crate::hub::safe_rfilename(n))) {
            return Err(invalid("model.files", "are the files that the model's fit named"));
        }
        if revision.is_some() != files.is_some() {
            let field = if revision.is_some() { "model.files" } else { "model.revision" };
            return Err(invalid(field, "model.revision and model.files are given together, as the fit's question names them"));
        }
        if revision.is_some() {
            crate::hub::parse_spec(&self.hub_target()).map_err(|e| invalid("model.repo", e.message))?;
        }
        match &self.model.path {
            None if revision.is_some() => {}
            None => {
                return Err(invalid(
                    "model.path",
                    "is not set. A model from the Hub is fetched at its start with model.repo, model.revision and model.files from its accepted fit",
                ));
            }
            Some(p) if !p.is_absolute() => return Err(invalid("model.path", "must be an absolute path")),
            // Runner reads "a=b" after -m as "serve b under the name a", in any part of the path.
            Some(p) if p.as_os_str().as_encoded_bytes().contains(&b'=') => {
                return Err(invalid("model.path", "has a '=', which Runner takes for its NAME=PATH form. Rename it or link to it"));
            }
            Some(_) => {}
        }
        // Runner has no way to hold a load to a digest, and this program does not read the model file: a digest
        // here would be a promise that nobody keeps.
        if self.model.sha256.as_deref().is_some_and(|s| !s.is_empty()) {
            return Err(invalid("model.sha256", "is not supported by this version yet: Runner cannot hold a load to it"));
        }
        let s = &self.server;
        match s.context.as_ref().map(|c| (c.mode.as_str(), c.tokens)) {
            None | Some(("auto", None)) => {}
            Some(("fixed", Some(n))) if (1..=INT_MAX).contains(&n) => {}
            _ => return Err(invalid("server.context", "must be {\"mode\":\"fixed\",\"tokens\":N} or {\"mode\":\"auto\"}")),
        }
        if let Some(kv) = &s.kv
            && !["auto", "f16", "q8", "k8v4", "fp4"].contains(&kv.as_str())
        {
            return Err(invalid("server.kv", "must be auto, f16, q8, k8v4 or fp4"));
        }
        if s.slots.is_some_and(|n| !(1..=16).contains(&n)) {
            return Err(invalid("server.slots", "must be from 1 to 16"));
        }
        if s.idle_unload_s.is_some_and(|n| n > INT_MAX) {
            return Err(invalid("server.idle_unload_s", "is too large"));
        }
        if s.idle_unload_s.is_some() && s.slots.unwrap_or(1) > 1 {
            return Err(invalid("server.idle_unload_s", "works with one slot only"));
        }
        match s.gpu.as_ref().map(|g| (g.mode.as_str(), g.layers)) {
            None | Some(("auto" | "off", None)) => {}
            Some(("layers", Some(1..=100_000))) => {}
            Some(("layers", Some(0))) => return Err(invalid("server.gpu", "0 layers is the mode off")),
            Some(_) => return Err(invalid("server.gpu", "must have the mode auto, off, or layers with 1 to 100000 in layers")),
        }
        let mut set = Settings {
            cpu_moe: match &s.cpu_moe {
                v if unset("server.cpu_moe", v) => None,
                Value::String(w) if w == "all" => Some(CpuMoe::All),
                Value::String(w) if w == "auto" => Some(CpuMoe::Auto),
                Value::Number(n) if n.as_u64().is_some_and(|n| (1..=u64::from(INT_MAX)).contains(&n)) => {
                    Some(CpuMoe::Layers(n.as_u64().unwrap_or(1) as u32))
                }
                _ => return Err(invalid("server.cpu_moe", "must be all, auto, or a number of layers from 1")),
            },
            ..Settings::default()
        };
        if self.is_cpu_only() && set.cpu_moe.is_some() {
            return Err(invalid("server.cpu_moe", "places expert banks beside a GPU, and gpu is off"));
        }
        if let Some(l) = group::<LoraDoc>("server.lora", &s.lora)? {
            let path = absolute("server.lora.path", l.path)?;
            if l.scale.is_some_and(|f| !f.is_finite() || f < 0.0 || f > f64::from(f32::MAX)) {
                return Err(invalid("server.lora.scale", "must be a number from 0"));
            }
            set.lora = Some((path, l.scale));
        }
        if !unset("server.adapters", &s.adapters) {
            let all: Vec<AdapterDoc> = serde_json::from_value(s.adapters.clone()).map_err(|e| invalid("server.adapters", e))?;
            if all.len() > 16 {
                return Err(invalid("server.adapters", "at most 16"));
            }
            for a in all {
                let name_ok = (1..64).contains(&a.name.len()) && a.name.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b));
                if !name_ok {
                    return Err(invalid("server.adapters", "a name is 1 to 63 of letters, digits, '.', '_' and '-'"));
                }
                if set.adapters.iter().any(|(n, _)| *n == a.name) {
                    return Err(invalid("server.adapters", format!("the name {} is there twice", a.name)));
                }
                set.adapters.push((a.name, absolute("server.adapters", Some(a.path))?));
            }
            if set.lora.is_some() {
                return Err(invalid(
                    "server.adapters",
                    "exclude server.lora: one adapter for every request, or adapters named per request",
                ));
            }
            if !self.is_cpu_only() {
                return Err(invalid("server.adapters", "Runner applies them on the CPU only: set gpu to off"));
            }
        }
        if let Some(d) = group::<DraftDoc>("server.draft", &s.draft)? {
            let source = match (d.source.as_deref(), d.path) {
                (Some("model"), p) => DraftSource::Model(absolute("server.draft.path", p)?),
                (Some("mtp_file"), p) => DraftSource::MtpFile(absolute("server.draft.path", p)?),
                (Some("mtp"), None) => DraftSource::Mtp,
                (Some("lookup"), None) => DraftSource::Lookup,
                (Some("mtp" | "lookup"), Some(_)) => return Err(invalid("server.draft.path", "is for the sources model and mtp_file")),
                _ => return Err(invalid("server.draft.source", "must be model, mtp, mtp_file or lookup")),
            };
            if d.k.is_some_and(|k| !(1..=15).contains(&k)) {
                return Err(invalid("server.draft.k", "must be from 1 to 15"));
            }
            set.draft = Some(Draft { source, k: d.k });
        }
        if let Some(r) = group::<ReasoningDoc>("server.reasoning", &s.reasoning)? {
            if r.budget_tokens.is_some_and(|n| n > INT_MAX) {
                return Err(invalid("server.reasoning.budget_tokens", "is too large"));
            }
            if r.temperature.is_some_and(|t| !(0.0..=2.0).contains(&t)) {
                return Err(invalid("server.reasoning.temperature", "must be from 0 to 2"));
            }
            (set.reasoning_budget, set.reasoning_temperature, set.loop_guard) = (r.budget_tokens, r.temperature, r.loop_guard);
        }
        if s.qwen4_extended_context == Some(true) && (self.context_tokens().is_none() || s.inkling2_cuda == true) {
            return Err(invalid("server.qwen4_extended_context", "requires a fixed context and cannot be combined with Inkling CUDA"));
        }
        set.inkling2_cuda = match &s.inkling2_cuda {
            Value::Null => false,
            Value::Bool(b) => *b,
            _ => return Err(invalid("server.inkling2_cuda", "must be true or false")),
        };
        if let Some(l) = group::<LimitsDoc>("limits", &self.limits)? {
            for (field, pct) in [("limits.reserve_vram_pct", l.reserve_vram_pct), ("limits.reserve_ram_pct", l.reserve_ram_pct)] {
                if pct.is_some_and(|p| p > 100) {
                    return Err(invalid(field, "must be from 0 to 100"));
                }
            }
            if !(-1000..=1000).contains(&l.vram_priority) {
                return Err(invalid("limits.vram_priority", "must be from -1000 to 1000"));
            }
            (set.reserve_vram, set.reserve_ram, set.vram_priority) = (l.reserve_vram_pct, l.reserve_ram_pct, l.vram_priority);
        }
        if let Some(t) = group::<TrustDoc>("trust", &self.trust)? {
            set.public_key = t.public_key.map(|p| absolute("trust.public_key", Some(p))).transpose()?;
            set.bundle = t.bundle.map(|p| absolute("trust.bundle", Some(p))).transpose()?;
            set.require_signed = t.require_signed;
            if set.public_key.is_none() {
                let field = if t.require_signed { "trust.require_signed" } else { "trust.bundle" };
                return Err(invalid(field, "needs trust.public_key, the key a signature is verified with"));
            }
        }
        if let Some(r) = group::<RequestDefaultsDoc>("request_defaults", &self.request_defaults)? {
            if r.reasoning_effort.as_deref().is_some_and(|e| !e.is_empty() && !EFFORTS.contains(&e)) {
                return Err(invalid("request_defaults.reasoning_effort", format!("must be one of {}", EFFORTS.join(", "))));
            }
            if r.confirm_below.is_some_and(|p| !(p > 0.0 && p < 1.0)) {
                return Err(invalid("request_defaults.confirm_below", "must be a probability strictly between 0 and 1"));
            }
            set.request_defaults = json!({
                "enable_thinking": r.enable_thinking,
                "preserve_thinking": r.preserve_thinking,
                "reasoning_effort": r.reasoning_effort.filter(|e| !e.is_empty()),
                "confirm_below": r.confirm_below,
            });
        }
        Ok(set)
    }

    pub fn model_path(&self) -> &Path {
        self.model.path.as_deref().unwrap_or(Path::new(""))
    }

    /// `owner/repo` or `owner/repo:TAG`, as Runner's `--pull` takes it.
    fn hub_target(&self) -> String {
        let repo = self.model.repo.as_deref().unwrap_or("");
        match self.model.tag.as_deref().filter(|t| !t.is_empty()) {
            Some(tag) => format!("{repo}:{tag}"),
            None => repo.to_string(),
        }
    }

    /// What a start fetches when the file is not there: the model, the revision its fit read and the files it
    /// named. None for every model that is not from the Hub, or has no accepted fit: those never reach the network.
    pub fn fetch_spec(&self) -> Option<(String, String, Vec<String>)> {
        let m = &self.model;
        let revision = m.revision.clone().filter(|r| !r.is_empty())?;
        let files = m.files.clone().filter(|f| !f.is_empty())?;
        (m.source.as_deref() == Some("hub")).then(|| (self.hub_target(), revision, files))
    }

    /// The same profile, served from the file a start fetched.
    pub fn served_from(&self, path: &Path) -> Result<Profile, ApiError> {
        if !path.is_absolute() || path.as_os_str().as_encoded_bytes().contains(&b'=') {
            let why = format!("the fetched file {} is not one Runner can be given after -m", path.display());
            return Err(ApiError::new(Code::Internal, why));
        }
        let mut p = self.clone();
        p.model.path = Some(path.to_path_buf());
        Ok(p)
    }

    /// Whether the context is chosen at each start.
    pub fn context_is_auto(&self) -> bool {
        self.server.context.as_ref().is_some_and(|c| c.mode == "auto")
    }

    pub fn kv(&self) -> Option<&str> {
        self.server.kv.as_deref()
    }

    /// The fixed context the profile asks for: None for `auto` and for Runner's own default.
    pub fn context_tokens(&self) -> Option<u32> {
        self.server.context.as_ref().filter(|c| c.mode != "auto").and_then(|c| c.tokens)
    }

    pub fn slots(&self) -> u32 {
        self.server.slots.unwrap_or(1)
    }

    pub fn has_lora(&self) -> bool {
        self.set.lora.is_some()
    }

    pub fn has_adapters(&self) -> bool {
        !self.set.adapters.is_empty()
    }

    pub fn idle_unload_set(&self) -> bool {
        self.server.idle_unload_s.is_some()
    }

    pub fn cpu_moe(&self) -> Option<&CpuMoe> {
        self.set.cpu_moe.as_ref()
    }

    pub fn draft(&self) -> Option<&Draft> {
        self.set.draft.as_ref()
    }

    pub fn qwen4_extended_context(&self) -> bool {
        self.server.qwen4_extended_context == Some(true)
    }

    pub fn inkling2_cuda(&self) -> bool {
        self.set.inkling2_cuda
    }

    pub fn reserve_ram(&self) -> Option<u32> {
        self.set.reserve_ram
    }

    /// What the harness is asked to send with each request, as Runner has no default of its own for these. Null
    /// when nothing is asked.
    pub fn request_defaults(&self) -> Value {
        self.set.request_defaults.clone()
    }

    /// Runner's arguments for a start with the context `-c` as given, or as the profile has it when `context` is
    /// None. The four the supervisor owns come first and are not fields of a profile.
    pub fn arguments(&self, port: u16, parent: u32) -> Vec<OsString> {
        self.arguments_with(port, parent, None)
    }

    pub fn arguments_with(&self, port: u16, parent: u32, chosen: Option<(u32, Option<&str>)>) -> Vec<OsString> {
        self.serve_arguments(port.to_string(), parent.to_string(), chosen)
    }

    /// The preview uses placeholders until the supervisor has claimed a port.
    pub(crate) fn serve_arguments(&self, port: String, parent: String, chosen: Option<(u32, Option<&str>)>) -> Vec<OsString> {
        let mut a: Vec<OsString> = vec!["--serve".into(), "--port".into(), port.into(), "--parent-pid".into(), parent.into()];
        a.extend(self.words(true, chosen));
        a
    }

    pub(crate) fn model_arguments(&self) -> Vec<OsString> {
        self.words(true, None)
    }

    pub(crate) fn fit_arguments(&self) -> Vec<OsString> {
        self.words(false, None)
    }

    /// The fit's question at a context of the start's choosing, with the profile's own cache format.
    pub(crate) fn fit_arguments_at(&self, tokens: u32) -> Vec<OsString> {
        self.words(false, Some((tokens, None)))
    }

    /// The fields set that Runner would do without in silence where the model or the computer has no use for
    /// them: these are held to a fit before a start.
    pub fn gated(&self) -> Vec<&'static str> {
        let set = &self.set;
        let mut out = vec![];
        if self.qwen4_extended_context() {
            out.push("server.qwen4_extended_context");
        }
        if set.inkling2_cuda {
            out.push("server.inkling2_cuda");
        }
        if set.cpu_moe.is_some() {
            out.push("server.cpu_moe");
        }
        if matches!(set.draft.as_ref().map(|d| &d.source), Some(DraftSource::Mtp | DraftSource::MtpFile(_))) {
            out.push("server.draft");
        }
        if set.reserve_ram.is_some() {
            out.push("limits.reserve_ram_pct");
        }
        out
    }

    /// The environment Runner gets beside the supervisor's own, for the fit and for the start alike.
    pub fn environment(&self) -> Vec<(String, String)> {
        let mut env = Vec::new();
        if self.set.inkling2_cuda {
            env.push((INKLING2_CUDA.into(), "1".into()));
        }
        if self.qwen4_extended_context()
            && let Some(n) = self.context_tokens()
        {
            env.push(("RUNNER_QWEN4_CTX_CAP".into(), n.to_string()));
        }
        env
    }

    /// Runner's words for the model. The fit gets those that decide where the model goes and how much memory it
    /// takes, which are the ones Runner's fit reads; a start gets all of them.
    fn words(&self, serve: bool, chosen: Option<(u32, Option<&str>)>) -> Vec<OsString> {
        let mut a: Vec<OsString> = if serve { Vec::new() } else { vec!["--info".into(), "fit".into(), "--format".into(), "json".into()] };
        a.push("-m".into());
        a.push(self.model_path().into());
        let mut flag = |name: &str, value: Option<String>| {
            if let Some(v) = value {
                a.push(name.into());
                a.push(v.into());
            }
        };
        let (s, set) = (&self.server, &self.set);
        let tokens = chosen.map(|(n, _)| n).or_else(|| s.context.as_ref().and_then(|c| c.tokens));
        let kv = chosen.and_then(|(_, kv)| kv).or(s.kv.as_deref());
        flag("-c", tokens.map(|n| n.to_string()));
        // Runner selects the cache format when --kv is omitted. Only serving accepts --ttl.
        flag("--kv", kv.filter(|k| *k != "auto").map(str::to_owned));
        flag("--parallel", s.slots.filter(|n| *n > 1).map(|n| n.to_string()));
        if serve {
            flag("--ttl", s.idle_unload_s.map(|n| n.to_string()));
        }
        flag("--gpu", s.gpu.as_ref().map(|g| g.layers.map_or_else(|| g.mode.clone(), |n| n.to_string())));
        let reserve: Vec<String> = [("vram", set.reserve_vram), ("ram", set.reserve_ram)]
            .into_iter()
            .filter_map(|(name, p)| p.map(|p| format!("{name}={p}")))
            .collect();
        flag("--reserve", Some(reserve.join(",")).filter(|r| !r.is_empty()));
        match &set.draft {
            Some(Draft { source: DraftSource::Mtp, .. }) => flag("--draft", Some("mtp".into())),
            Some(Draft { source: DraftSource::MtpFile(p), .. }) => flag("--draft", Some(format!("mtp:{}", p.display()))),
            Some(Draft { source: DraftSource::Model(p), .. }) if serve => flag("--draft", Some(p.display().to_string())),
            Some(Draft { source: DraftSource::Lookup, .. }) if serve => flag("--draft", Some("lookup".into())),
            _ => {}
        }
        if serve {
            flag("--draft-k", set.draft.as_ref().and_then(|d| d.k).map(|k| k.to_string()));
            if let Some((path, scale)) = &set.lora {
                flag("--lora", Some(path.display().to_string()));
                flag("--lora-scale", scale.map(number));
            }
            for (name, path) in &set.adapters {
                flag("--adapter", Some(format!("{name}={}", path.display())));
            }
            flag("--reasoning-budget", set.reasoning_budget.map(|n| n.to_string()));
            flag("--reasoning-temp", set.reasoning_temperature.map(number));
            flag("--vram-priority", Some(set.vram_priority).filter(|p| *p != 0).map(|p| p.to_string()));
            flag("--model-pubkey", set.public_key.as_ref().map(|p| p.display().to_string()));
            flag("--model-sig", set.bundle.as_ref().map(|p| p.display().to_string()));
        }
        // Last, as `--cpu-moe` takes the word after it when that is `auto` or a number.
        match &set.cpu_moe {
            Some(CpuMoe::All) => a.push("--cpu-moe".into()),
            Some(CpuMoe::Auto) => a.extend(["--cpu-moe".into(), "auto".into()]),
            Some(CpuMoe::Layers(n)) => a.extend(["--cpu-moe".into(), n.to_string().into()]),
            None => {}
        }
        if serve && set.loop_guard {
            a.push("--loop-guard".into());
        }
        if serve && set.require_signed {
            a.push("--require-signed-model".into());
        }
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
        set(&mut v, key, value);
        v
    }
    /// `a.b.c` = value, making the objects on the way.
    fn set(v: &mut Value, key: &str, value: Value) {
        let mut at = v;
        let parts: Vec<&str> = key.split('.').collect();
        for p in &parts[..parts.len() - 1] {
            if !at[*p].is_object() {
                at[*p] = json!({});
            }
            at = &mut at[*p];
        }
        at[parts[parts.len() - 1]] = value;
    }
    fn words(p: &Profile) -> Vec<String> {
        p.arguments(18200, 42).into_iter().map(|a| a.into_string().unwrap()).collect()
    }
    fn fit_words(p: &Profile) -> Vec<String> {
        p.fit_arguments().into_iter().map(|a| a.into_string().unwrap()).collect()
    }

    #[test]
    fn profile_minimum_must_be_a_version() {
        assert!(load(with("min_runner", json!("1.twenty.3"))).is_err());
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

    /// One golden list of words for each field, for the start and for the fit.
    #[test]
    fn each_field_has_its_words_and_the_fit_gets_those_of_placement() {
        let base = ["--serve", "--port", "18200", "--parent-pid", "42", "-m", "/m/a.gguf"];
        let fit = ["--info", "fit", "--format", "json", "-m", "/m/a.gguf"];
        let off = json!({"mode": "off"});
        for (key, value, serve, fitted) in [
            ("server.cpu_moe", json!("all"), vec!["--cpu-moe"], vec!["--cpu-moe"]),
            ("server.cpu_moe", json!("auto"), vec!["--cpu-moe", "auto"], vec!["--cpu-moe", "auto"]),
            ("server.cpu_moe", json!(6), vec!["--cpu-moe", "6"], vec!["--cpu-moe", "6"]),
            ("server.lora", json!({"path": "/l/a.gguf"}), vec!["--lora", "/l/a.gguf"], vec![]),
            ("server.lora", json!({"path": "/l/a.gguf", "scale": 0.5}), vec!["--lora", "/l/a.gguf", "--lora-scale", "0.5"], vec![]),
            (
                "server.draft",
                json!({"source": "model", "path": "/d/s.gguf", "k": 4}),
                vec!["--draft", "/d/s.gguf", "--draft-k", "4"],
                vec![],
            ),
            ("server.draft", json!({"source": "mtp"}), vec!["--draft", "mtp"], vec!["--draft", "mtp"]),
            (
                "server.draft",
                json!({"source": "mtp_file", "path": "/d/h.gguf"}),
                vec!["--draft", "mtp:/d/h.gguf"],
                vec!["--draft", "mtp:/d/h.gguf"],
            ),
            ("server.draft", json!({"source": "lookup", "k": 8}), vec!["--draft", "lookup", "--draft-k", "8"], vec![]),
            ("server.reasoning", json!({"budget_tokens": 0}), vec!["--reasoning-budget", "0"], vec![]),
            ("server.reasoning", json!({"temperature": 0, "loop_guard": true}), vec!["--reasoning-temp", "0", "--loop-guard"], vec![]),
            ("limits.reserve_vram_pct", json!(80), vec!["--reserve", "vram=80"], vec!["--reserve", "vram=80"]),
            (
                "limits",
                json!({"reserve_vram_pct": 80, "reserve_ram_pct": 0}),
                vec!["--reserve", "vram=80,ram=0"],
                vec!["--reserve", "vram=80,ram=0"],
            ),
            ("limits.vram_priority", json!(-5), vec!["--vram-priority", "-5"], vec![]),
            ("trust", json!({"public_key": "/k/p.pem"}), vec!["--model-pubkey", "/k/p.pem"], vec![]),
            (
                "trust",
                json!({"public_key": "/k/p.pem", "bundle": "/k/m.sig", "require_signed": true}),
                vec!["--model-pubkey", "/k/p.pem", "--model-sig", "/k/m.sig", "--require-signed-model"],
                vec![],
            ),
        ] {
            let p = load(with(key, value.clone())).unwrap_or_else(|e| panic!("{key} {value}: {e:?}"));
            assert_eq!(words(&p)[..7], base);
            assert_eq!(words(&p)[7..], serve, "{key} {value}");
            assert_eq!(fit_words(&p)[..6], fit);
            assert_eq!(fit_words(&p)[6..], fitted, "{key} {value}");
            assert!(p.environment().is_empty());
        }
        let mut v = with("server.adapters", json!([{"name": "a", "path": "/l/a.gguf"}, {"name": "b.1", "path": "/l/b=c.gguf"}]));
        set(&mut v, "server.gpu", off);
        let p = load(v).unwrap();
        assert_eq!(words(&p)[7..], ["--gpu", "off", "--adapter", "a=/l/a.gguf", "--adapter", "b.1=/l/b=c.gguf"]);
        assert_eq!(fit_words(&p)[6..], ["--gpu", "off"]);
        let p = load(with("server.inkling2_cuda", json!(true))).unwrap();
        assert_eq!(p.environment(), [(INKLING2_CUDA.to_string(), "1".to_string())]);
        assert_eq!(words(&p).len(), 7);
        // `--cpu-moe` comes after every word that takes a value, so that it never takes one of theirs.
        let mut v = with("server.cpu_moe", json!("all"));
        set(&mut v, "limits.reserve_vram_pct", json!(50));
        set(&mut v, "server.reasoning.loop_guard", json!(true));
        assert_eq!(words(&load(v).unwrap())[7..], ["--reserve", "vram=50", "--cpu-moe", "--loop-guard"]);
    }

    #[test]
    fn a_chosen_context_replaces_auto_in_the_start_and_the_fit() {
        let mut v = with("server.context", json!({"mode": "auto"}));
        set(&mut v, "server.kv", json!("auto"));
        let p = load(v).unwrap();
        assert!(p.context_is_auto());
        assert_eq!(words(&p).len(), 7, "auto has no words of its own");
        let chosen: Vec<_> = p.arguments_with(1, 2, Some((16384, Some("q8")))).into_iter().skip(5).collect();
        assert_eq!(chosen, ["-m", "/m/a.gguf", "-c", "16384", "--kv", "q8"]);
    }

    #[test]
    fn the_designs_own_example_is_read() {
        let mut v = json!({
          "schema": "dojo.runner.profile.v1", "profile_id": "p", "name": "Inkling 2 Mini Q4", "revision": 3,
          "model": {"source": "hub", "repo": "unsloth/Inkling-2-Mini-GGUF", "tag": "Q4", "path": null, "sha256": null},
          "server": {"context": {"mode": "fixed", "tokens": 32768}, "kv": "auto", "slots": 1, "idle_unload_s": null,
            "gpu": {"mode": "auto", "layers": null}, "cpu_moe": null, "lora": null, "adapters": [], "draft": null,
            "reasoning": {"budget_tokens": null, "temperature": null, "loop_guard": false}, "inkling2_cuda": true},
          "request_defaults": {"enable_thinking": null, "preserve_thinking": null, "reasoning_effort": null, "confirm_below": null},
          "limits": {"reserve_vram_pct": null, "reserve_ram_pct": null, "vram_priority": 0},
          "trust": {"require_signed": false, "public_key": null, "bundle": null}, "min_runner": "1.25.0"});
        assert_eq!(load(v.clone()).unwrap_err().details["field"], "model.path");
        v["model"]["path"] = json!("/m/a.gguf");
        let p = load(v).unwrap();
        assert!(p.inkling2_cuda());
        assert!(p.request_defaults().is_null(), "nothing is asked of the harness");
        assert_eq!(words(&p)[7..], ["-c", "32768", "--gpu", "auto"]);
    }

    #[test]
    fn request_defaults_are_kept_for_the_harness_and_are_no_words() {
        let p =
            load(with("request_defaults", json!({"enable_thinking": false, "reasoning_effort": "high", "confirm_below": 0.4}))).unwrap();
        assert_eq!(
            p.request_defaults(),
            json!({"enable_thinking": false, "preserve_thinking": null, "reasoning_effort": "high", "confirm_below": 0.4})
        );
        assert_eq!(words(&p).len(), 7);
    }

    #[test]
    fn what_cannot_be_kept_is_refused_by_name() {
        for (key, value, field) in [
            ("trust.require_signed", json!(true), "trust.require_signed"),
            ("trust.bundle", json!("/k/m.sig"), "trust.bundle"),
            ("trust.public_key", json!("k.pem"), "trust.public_key"),
            ("trust.signer", json!(null), "trust"),
            ("limits.reserve_vram_pct", json!(101), "limits.reserve_vram_pct"),
            ("limits.reserve_ram_pct", json!(-1), "limits"),
            ("limits.vram_priority", json!(1001), "limits.vram_priority"),
            ("limits.share", json!(null), "limits"),
            ("request_defaults.enable_thinking", json!("yes"), "request_defaults"),
            ("request_defaults.reasoning_effort", json!("extreme"), "request_defaults.reasoning_effort"),
            ("request_defaults.confirm_below", json!(1), "request_defaults.confirm_below"),
            ("request_defaults.confirm_below", json!(0), "request_defaults.confirm_below"),
            ("request_defaults.temperature", json!(null), "request_defaults"),
            ("server.reasoning", json!({"temperature": 2.5}), "server.reasoning.temperature"),
            ("server.reasoning", json!({"budget_tokens": -1}), "server.reasoning"),
            ("server.reasoning", json!({"effort": null}), "server.reasoning"),
            ("server.cpu_moe", json!(0), "server.cpu_moe"),
            ("server.cpu_moe", json!(true), "server.cpu_moe"),
            ("server.cpu_moe", json!(false), "server.cpu_moe"),
            ("server.lora", json!({"scale": 1}), "server.lora.path"),
            ("server.lora", json!({"path": "a.gguf"}), "server.lora.path"),
            ("server.lora", json!({"path": "/a.gguf", "scale": -1}), "server.lora.scale"),
            ("server.adapters", json!([{"name": "a", "path": "/a"}]), "server.adapters"),
            ("server.draft", json!({"source": "mtp", "path": "/x"}), "server.draft.path"),
            ("server.draft", json!({"source": "model"}), "server.draft.path"),
            ("server.draft", json!({"source": "eagle"}), "server.draft.source"),
            ("server.draft", json!({"source": "lookup", "k": 16}), "server.draft.k"),
            ("server.draft", json!({"path": "/x"}), "server.draft.source"),
            ("server.inkling2_cuda", json!(1), "server.inkling2_cuda"),
            ("server.slots", json!(17), "server.slots"),
            ("server.idle_unload_s", json!(2147483648u32), "server.idle_unload_s"),
            ("server.context", json!({"mode":"fixed", "tokens":2147483648u32}), "server.context"),
            ("server.cpu_moe", json!(2147483648u32), "server.cpu_moe"),
            ("server.lora", json!({"path":"/a", "scale":1e50}), "server.lora.scale"),
            ("server.reasoning.budget_tokens", json!(2147483648u32), "server.reasoning.budget_tokens"),
            ("server.gpu", json!({"mode": "layers", "layers": 0}), "server.gpu"),
            ("model.sha256", json!("ab"), "model.sha256"),
            ("model.source", json!("ftp"), "model.source"),
            ("model.path", json!("a.gguf"), "model.path"),
            ("model.path", json!("/m/a=b.gguf"), "model.path"),
            ("server.context", json!({"mode": "auto", "tokens": 4096}), "server.context"),
            ("server.context", json!({"mode": "fixed"}), "server.context"),
            ("server.kv", json!("f32"), "server.kv"),
            ("server.extra_args", json!("-x"), "profile"),
            ("env", json!({"A": "1"}), "profile"),
            ("profile_id", json!("q"), "profile_id"),
        ] {
            let v = with(key, value.clone());
            let e = load(v).unwrap_err();
            assert_eq!((e.code, &e.details["field"]), (Code::ProfileInvalid, &json!(field)), "{key} {value}: {}", e.message);
        }
        let mut v = with("server.slots", json!(2));
        set(&mut v, "server.idle_unload_s", json!(30));
        assert_eq!(load(v).unwrap_err().details["field"], "server.idle_unload_s");
        let mut v = with("server.lora", json!({"path": "/l/a.gguf"}));
        set(&mut v, "server.adapters", json!([{"name": "a", "path": "/l/b.gguf"}]));
        set(&mut v, "server.gpu", json!({"mode": "off"}));
        assert_eq!(load(v).unwrap_err().details["field"], "server.adapters");
        let mut v = with("server.cpu_moe", json!("auto"));
        set(&mut v, "server.gpu", json!({"mode": "off"}));
        assert_eq!(load(v).unwrap_err().details["field"], "server.cpu_moe");
        let mut v = with("server.adapters", json!([{"name": "a", "path": "/l/a.gguf"}, {"name": "a", "path": "/l/b.gguf"}]));
        set(&mut v, "server.gpu", json!({"mode": "off"}));
        assert_eq!(load(v).unwrap_err().details["field"], "server.adapters");
        assert_eq!(Profile::load(Path::new("/nonexistent"), "p").unwrap_err().code, Code::NotFound);
        assert_eq!(Profile::load(Path::new("/nonexistent"), "../p").unwrap_err().code, Code::InvalidRequest);
    }

    /// A model from the Hub with its accepted fit's revision and files needs no path: a start fetches it. Nothing
    /// else does, and the two are given together.
    #[test]
    fn a_hub_model_with_its_fit_needs_no_path() {
        let rev = "0123456789abcdef0123456789abcdef01234567";
        let hub = |model: Value| json!({"schema": PROFILE_SCHEMA, "profile_id": "p", "model": model});
        let p =
            load(hub(json!({"source": "hub", "repo": "o/m", "tag": "Q4", "revision": rev, "files": ["Q4/m.gguf"], "path": null}))).unwrap();
        assert_eq!(p.fetch_spec(), Some(("o/m:Q4".to_string(), rev.to_string(), vec!["Q4/m.gguf".to_string()])));
        assert_eq!(p.served_from(Path::new("/c/o--m/Q4/m.gguf")).unwrap().model_path(), Path::new("/c/o--m/Q4/m.gguf"));
        assert!(p.served_from(Path::new("/c/a=b.gguf")).is_err());
        let local = load(with("model.source", json!("local"))).unwrap();
        assert_eq!(local.fetch_spec(), None, "never the network");
        for (model, field) in [
            (json!({"source": "hub", "repo": "o/m"}), "model.path"),
            (json!({"repo": "o/m", "revision": rev, "files": ["m.gguf"]}), "model.revision"),
            (json!({"source": "hub", "repo": "o/m", "revision": rev}), "model.files"),
            (json!({"source": "hub", "repo": "o/m", "files": ["m.gguf"]}), "model.revision"),
            (json!({"source": "hub", "repo": "o/m", "revision": "main", "files": ["m.gguf"]}), "model.revision"),
            (json!({"source": "hub", "repo": "o/m", "revision": rev, "files": ["../m.gguf"]}), "model.files"),
            (json!({"source": "hub", "repo": "o/../m", "revision": rev, "files": ["m.gguf"]}), "model.repo"),
        ] {
            let e = load(hub(model.clone())).unwrap_err();
            assert_eq!(e.details["field"], json!(field), "{model}: {}", e.message);
        }
    }

    #[test]
    fn not_set_is_null_empty_or_runners_own_default() {
        for (key, value) in [
            ("server.cpu_moe", json!(null)),
            ("server.cpu_moe", json!("")),
            ("server.lora", json!({})),
            ("server.lora", json!({"path": null, "scale": null})),
            ("server.adapters", json!([])),
            ("server.draft", json!(null)),
            ("server.draft", json!({})),
            ("server.reasoning", json!({"budget_tokens": null, "temperature": null, "loop_guard": false})),
            ("server.inkling2_cuda", json!(false)),
            ("limits", json!({"vram_priority": 0})),
            ("trust", json!({"require_signed": false, "public_key": null, "bundle": null})),
            ("request_defaults", json!({"reasoning_effort": ""})),
            ("model.sha256", json!("")),
        ] {
            let p = load(with(key, value.clone())).unwrap_or_else(|e| panic!("{key} {value}: {e:?}"));
            assert_eq!(words(&p).len(), 7, "{key} {value}");
            assert!(p.environment().is_empty() && p.request_defaults().is_null());
        }
    }
}
