use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

/// Persistent Deshi settings stored under `"settings"` in `~/.dojo/deshi.json`
/// (global) and `<cwd>/.dojo/deshi.json` (project, loaded only when trusted).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeshiSettings {
    #[serde(default, deserialize_with = "read_permission_settings")]
    pub permissions: crate::permissions::PermissionRules,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thinking_display: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_budget: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub soft_context: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_tokens: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_steps: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pin_context: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_guard: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_retries: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_base_delay_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub http_idle_timeout_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit_trailer: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub helper_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub helper_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vision_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vision_model: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct DeshiConfigEnvelope {
    #[serde(default)]
    settings: DeshiSettings,
}

fn read_permission_settings<'de, D>(
    deserializer: D,
) -> Result<crate::permissions::PermissionRules, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(decode_permission_settings(Value::deserialize(deserializer)?))
}

fn decode_permission_settings(raw: Value) -> crate::permissions::PermissionRules {
    serde_json::from_value(raw).unwrap_or_else(|_| crate::permissions::PermissionRules {
        allow: Vec::new(),
        deny: vec!["Malformed permissions settings".into()],
    })
}

impl DeshiSettings {
    /// Merges `other` on top of `self` (non-`None` fields in `other` win).
    pub fn merge_from(&mut self, other: DeshiSettings) {
        self.permissions.allow.extend(other.permissions.allow);
        self.permissions.deny.extend(other.permissions.deny);
        if other.profile.is_some() {
            self.profile = other.profile;
        }
        if other.default_model.is_some() {
            self.default_model = other.default_model;
        }
        if other.permission_mode.is_some() {
            self.permission_mode = other.permission_mode;
        }
        if other.thinking_display.is_some() {
            self.thinking_display = other.thinking_display;
        }
        if other.reasoning_budget.is_some() {
            self.reasoning_budget = other.reasoning_budget;
        }
        if other.reasoning_effort.is_some() {
            self.reasoning_effort = other.reasoning_effort;
        }
        if other.soft_context.is_some() {
            self.soft_context = other.soft_context;
        }
        if other.max_tokens.is_some() {
            self.max_tokens = other.max_tokens;
        }
        if other.max_steps.is_some() {
            self.max_steps = other.max_steps;
        }
        if other.color.is_some() {
            self.color = other.color;
        }
        if other.pin_context.is_some() {
            self.pin_context = other.pin_context;
        }
        if other.loop_guard.is_some() {
            self.loop_guard = other.loop_guard;
        }
        if other.max_retries.is_some() {
            self.max_retries = other.max_retries;
        }
        if other.retry_base_delay_ms.is_some() {
            self.retry_base_delay_ms = other.retry_base_delay_ms;
        }
        if other.http_idle_timeout_ms.is_some() {
            self.http_idle_timeout_ms = other.http_idle_timeout_ms;
        }
        if other.commit_trailer.is_some() {
            self.commit_trailer = other.commit_trailer;
        }
        if other.helper_model.is_some() {
            self.helper_model = other.helper_model;
        }
        if other.vision_url.is_some() {
            self.vision_url = other.vision_url;
        }
        if other.vision_model.is_some() {
            self.vision_model = other.vision_model;
        }
        if other.helper_url.is_some() {
            self.helper_url = other.helper_url;
        }
    }

    /// Merges a trusted project's settings on top of the global layer.
    ///
    /// `helper_url` is only ever taken from global settings: project settings must
    /// never redirect prompts to a new endpoint, even in a trusted project.
    pub fn project_merge_from(&mut self, other: DeshiSettings) {
        let mut other = other;
        other.helper_url = None;
        other.vision_url = None;
        other.vision_model = None;
        self.merge_from(other);
    }

    pub fn load_file(path: &Path) -> Self {
        let Ok(raw) = fs::read_to_string(path) else {
            return Self::default();
        };
        serde_json::from_str::<DeshiConfigEnvelope>(&raw)
            .map(|e| e.settings)
            .unwrap_or_else(|_| {
                // A bad value elsewhere in settings must not discard permission rules.
                let permissions = serde_json::from_str::<Value>(&raw)
                    .ok()
                    .and_then(|root| root.pointer("/settings/permissions").cloned())
                    .map(decode_permission_settings)
                    .unwrap_or_default();
                Self { permissions, ..Self::default() }
            })
    }

    /// Loads global `~/.dojo/deshi.json` and, when `project_trusted` is true, merges
    /// `<cwd>/.dojo/deshi.json` on top.
    pub fn load(cwd: &Path, project_trusted: bool) -> Self {
        let mut merged = Self::default();
        if let Some(global) = global_settings_path() {
            merged.merge_from(Self::load_file(&global));
        }
        if project_trusted {
            merged.project_merge_from(Self::load_file(&project_settings_path(cwd)));
        }
        merged
    }

    /// Updates a single key inside `settings` in `path`, preserving sibling keys like hooks.
    pub fn set_key_in_file(path: &Path, key: &str, value: Option<&str>) -> Result<()> {
        let parsed_val = match value {
            None => {
                validate_setting_key(key)?;
                None
            }
            Some(v) => Some(validate_setting_value(key, v)?),
        };

        Self::update_settings_file(path, |map| {
            match parsed_val {
                Some(value) => {
                    map.insert(key.to_string(), value);
                }
                None => {
                    map.remove(key);
                }
            }
            Ok(())
        })
    }

    pub(crate) fn update_permission_rules(
        path: &Path,
        update: impl FnOnce(&mut crate::permissions::PermissionRules) -> Result<()>,
    ) -> Result<()> {
        Self::update_settings_file(path, |map| {
            let mut rules = map
                .get("permissions")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .context("Existing permission settings have an invalid format")?
                .unwrap_or_default();
            update(&mut rules)?;
            rules.validate()?;
            map.insert("permissions".into(), serde_json::to_value(rules)?);
            Ok(())
        })
    }

    fn update_settings_file(
        path: &Path,
        update: impl FnOnce(&mut Map<String, Value>) -> Result<()>,
    ) -> Result<()> {
        let target = match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_symlink() => path.canonicalize()?,
            _ => path.to_path_buf(),
        };
        let parent = target
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        fs::create_dir_all(parent)?;
        let lock = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(target.with_extension("json.lock"))?;
        lock.lock()?;
        let mut root: Map<String, Value> = match fs::read_to_string(&target) {
            Ok(raw) if !raw.trim().is_empty() => {
                let value: Value =
                    serde_json::from_str(&raw).context("Existing settings are invalid JSON")?;
                value
                    .as_object()
                    .cloned()
                    .ok_or_else(|| anyhow!("Existing settings must be a JSON object"))?
            }
            Ok(_) => Map::new(),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Map::new(),
            Err(error) => return Err(error.into()),
        };
        let settings = root
            .entry("settings".to_string())
            .or_insert_with(|| Value::Object(Map::new()));
        if !settings.is_object() {
            *settings = Value::Object(Map::new());
        }
        let settings = settings.as_object_mut().expect("settings is object");
        update(settings)?;
        let mut file = tempfile::NamedTempFile::new_in(parent)?;
        serde_json::to_writer_pretty(file.as_file_mut(), &root)?;
        writeln!(file)?;
        file.persist(&target)
            .with_context(|| format!("Failed writing settings to {}", path.display()))?;
        Ok(())
    }

    pub fn format_summary(&self) -> String {
        let mut lines = Vec::new();
        let opt_str = |v: &Option<String>| v.as_deref().unwrap_or("(default)").to_string();
        let opt_u32 = |v: Option<u32>| v.map(|n| n.to_string()).unwrap_or_else(|| "(default)".into());
        let opt_usize =
            |v: Option<usize>| v.map(|n| n.to_string()).unwrap_or_else(|| "(default)".into());
        let opt_bool = |v: Option<bool>| {
            v.map(|b| b.to_string())
                .unwrap_or_else(|| "(default)".into())
        };
        lines.push(format!("  default_model:    {}", opt_str(&self.default_model)));
        lines.push(format!("  permission_mode:  {}", opt_str(&self.permission_mode)));
        lines.push(format!("  thinking_display: {}", opt_str(&self.thinking_display)));
        lines.push(format!("  reasoning_budget: {}", opt_u32(self.reasoning_budget)));
        lines.push(format!("  reasoning_effort: {}", opt_str(&self.reasoning_effort)));
        lines.push(format!("  soft_context:     {}", opt_u32(self.soft_context)));
        lines.push(format!("  max_tokens:       {}", opt_u32(self.max_tokens)));
        lines.push(format!("  profile:          {}", self.profile.as_deref().unwrap_or("auto")));
        lines.push(format!("  max_steps:        {}", opt_usize(self.max_steps)));
        lines.push(format!("  color:            {}", opt_bool(self.color)));
        lines.push(format!("  pin_context:      {}", opt_bool(self.pin_context)));
        lines.push(format!("  loop_guard:       {}", opt_bool(self.loop_guard)));
        lines.push(format!("  commit_trailer:   {}", opt_str(&self.commit_trailer)));
        lines.push(format!("  vision_model:    {}", opt_str(&self.vision_model)));
        lines.push(format!("  vision_url:      {}", self.vision_url.as_deref().map(redacted_helper_url).unwrap_or_else(|| "(off)".into())));
        lines.push(format!("  helper_model:    {}", opt_str(&self.helper_model)));
        lines.push(format!(
            "  helper_url:      {}",
            self.helper_url
                .as_deref()
                .map(redacted_helper_url)
                .unwrap_or_else(|| "(default)".into())
        ));
        lines.join("\n")
    }
}

/// Strictly validates an absolute HTTP/HTTPS URL and returns the validated value.
///
/// Rejects non-HTTP(S) schemes, missing hosts, userinfo, query strings and
/// fragments so callers never render or store an unexpected endpoint.
pub fn validate_helper_url(value: &str) -> Result<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("helper_url cannot be empty"));
    }
    if trimmed.contains('\\') {
        return Err(anyhow!("helper_url must not contain a backslash"));
    }
    if trimmed.chars().any(|c| c.is_control()) {
        return Err(anyhow!("helper_url must not contain control characters"));
    }

    let url = reqwest::Url::parse(trimmed)
        .map_err(|_| anyhow!("helper_url must be an absolute http:// or https:// URL"))?;

    if url.scheme() != "http" && url.scheme() != "https" {
        return Err(anyhow!("helper_url must use http or https"));
    }

    // Authority must exist and never carry userinfo (even empty).
    let authority = url.authority();
    if authority.is_empty() {
        return Err(anyhow!("helper_url must include a host"));
    }
    if authority.contains('@') {
        return Err(anyhow!("helper_url must not contain userinfo"));
    }

    // Query and fragment are not allowed anywhere.
    if url.query().is_some() {
        return Err(anyhow!("helper_url must not contain a query"));
    }
    if url.fragment().is_some() {
        return Err(anyhow!("helper_url must not contain a fragment"));
    }

    // Port 0 is not a dialable port.
    if url.port() == Some(0) {
        return Err(anyhow!("helper_url port must be >= 1"));
    }

    // The validated value is the trimmed URL; the stored value is never redacted.
    Ok(trimmed.to_string())
}


/// Redacted for display: only scheme and host (plus port) are ever shown.
pub fn redacted_helper_url(value: &str) -> String {
    let trimmed = value.trim();
    if let Ok(url) = reqwest::Url::parse(trimmed) {
        if url.scheme() == "http" || url.scheme() == "https" {
            return url.origin().ascii_serialization();
        }
    }
    "(invalid)".to_string()
}

fn parse_bool(v: &str) -> Result<bool> {
    match v.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "yes" | "on" => Ok(true),
        "false" | "0" | "no" | "off" => Ok(false),
        _ => Err(anyhow!("expected boolean (true/false), got '{v}'")),
    }
}

pub fn validate_setting_key(key: &str) -> Result<()> {
    match key {
        "default_model"
        | "profile"
        | "permission_mode"
        | "thinking_display"
        | "reasoning_budget"
        | "reasoning_effort"
        | "soft_context"
        | "max_tokens"
        | "max_steps"
        | "color"
        | "pin_context"
        | "loop_guard"
        | "max_retries"
        | "retry_base_delay_ms"
        | "http_idle_timeout_ms"
        | "commit_trailer"
        | "helper_model"
        | "helper_url"
        | "vision_url"
        | "vision_model"
        | "permissions" => Ok(()),
        _ => Err(anyhow!(
            "unknown setting '{key}' (valid: profile, default_model, permission_mode, thinking_display, reasoning_budget, reasoning_effort, soft_context, max_tokens, max_steps, color, pin_context, loop_guard, max_retries, retry_base_delay_ms, http_idle_timeout_ms, commit_trailer, helper_model, helper_url, vision_model, vision_url, permissions)"
        )),
    }
}

pub fn validate_setting_value(key: &str, value: &str) -> Result<Value> {
    validate_setting_key(key)?;
    let trimmed = value.trim();
    match key {
        "profile" => match trimmed {
            "auto" | "inkling-2-mini" | "default" => Ok(json!(trimmed)),
            _ => Err(anyhow!("Use auto, inkling-2-mini or default")),
        },
        "default_model" => {
            if trimmed.is_empty() {
                return Err(anyhow!("default_model cannot be empty"));
            }
            Ok(json!(trimmed))
        }
        "commit_trailer" => {
            if trimmed.is_empty() || trimmed.chars().any(char::is_control) || !trimmed.contains(':') {
                return Err(anyhow!("commit_trailer must be one Git trailer line"));
            }
            Ok(json!(trimmed))
        }
        "permission_mode" => match trimmed.to_ascii_lowercase().as_str() {
            "plan" | "manual" | "accept-edits" | "auto-review" | "auto" => {
                Ok(json!(trimmed.to_ascii_lowercase()))
            }
            _ => Err(anyhow!(
                "permission_mode must be plan|manual|accept-edits|auto-review|auto"
            )),
        },
        "thinking_display" => match trimmed.to_ascii_lowercase().as_str() {
            "collapsed" | "expanded" | "hidden" => Ok(json!(trimmed.to_ascii_lowercase())),
            _ => Err(anyhow!(
                "thinking_display must be collapsed|expanded|hidden"
            )),
        },
        "reasoning_effort" => match trimmed.to_ascii_lowercase().as_str() {
            "none" | "minimal" | "low" | "medium" | "high" | "xhigh" => {
                Ok(json!(trimmed.to_ascii_lowercase()))
            }
            _ => Err(anyhow!(
                "reasoning_effort must be none|minimal|low|medium|high|xhigh"
            )),
        },
        "reasoning_budget" => {
            let n: u32 = trimmed
                .parse()
                .map_err(|_| anyhow!("reasoning_budget must be a non-negative integer"))?;
            Ok(json!(n))
        }
        "soft_context" | "max_tokens" => {
            let n: u32 = trimmed
                .parse()
                .map_err(|_| anyhow!("{key} must be a positive integer"))?;
            if n == 0 {
                return Err(anyhow!("{key} must be >= 1"));
            }
            Ok(json!(n))
        }
        "max_steps" => {
            let n: usize = trimmed
                .parse()
                .map_err(|_| anyhow!("max_steps must be a positive integer"))?;
            if n == 0 {
                return Err(anyhow!("max_steps must be >= 1"));
            }
            Ok(json!(n))
        }
        "permissions" => {
            let rules: crate::permissions::PermissionRules = serde_json::from_str(value)?;
            rules.validate()?;
            Ok(serde_json::to_value(rules)?)
        }
        "vision_url" => {
            crate::vision::endpoint(trimmed)?;
            Ok(json!(trimmed))
        }
        "helper_model" | "vision_model" => {
            if trimmed.is_empty() {
                return Err(anyhow!("{key} cannot be empty"));
            }
            if trimmed.chars().any(|c| c.is_control()) {
                return Err(anyhow!("{key} must not contain control characters"));
            }
            Ok(json!(trimmed))
        }
        "helper_url" => {
            validate_helper_url(trimmed)?;
            Ok(json!(trimmed))
        }
        "color" | "pin_context" | "loop_guard" => Ok(json!(parse_bool(trimmed)?)),
        "max_retries" => {
            let n: u32 = trimmed
                .parse()
                .map_err(|_| anyhow!("max_retries must be a non-negative integer"))?;
            Ok(json!(n))
        }
        "retry_base_delay_ms" | "http_idle_timeout_ms" => {
            let n: u64 = trimmed
                .parse()
                .map_err(|_| anyhow!("{key} must be a non-negative integer (milliseconds)"))?;
            Ok(json!(n))
        }
        _ => unreachable!(),
    }
}

/// Persistent per-project trust decisions stored in `~/.dojo/trust.json`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TrustStore {
    #[serde(default)]
    pub projects: BTreeMap<String, bool>,
}

impl TrustStore {
    pub fn load_from(path: &Path) -> Self {
        fs::read_to_string(path)
            .ok()
            .and_then(|raw| serde_json::from_str::<Self>(&raw).ok())
            .unwrap_or_default()
    }

    pub fn load() -> Self {
        trust_store_path()
            .map(|p| Self::load_from(&p))
            .unwrap_or_default()
    }

    pub fn save_to(&self, path: &Path) -> Result<()> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let encoded = serde_json::to_string_pretty(self)?;
        fs::write(path, format!("{encoded}\n"))
            .with_context(|| format!("Failed writing trust store to {}", path.display()))
    }

    pub fn save(&self) -> Result<()> {
        let path = trust_store_path()
            .ok_or_else(|| anyhow!("Could not locate home directory for trust store"))?;
        self.save_to(&path)
    }

    fn key_for(cwd: &Path) -> String {
        cwd.canonicalize()
            .unwrap_or_else(|_| cwd.to_path_buf())
            .display()
            .to_string()
    }

    pub fn decision(&self, cwd: &Path) -> Option<bool> {
        self.projects.get(&Self::key_for(cwd)).copied()
    }

    pub fn is_trusted(&self, cwd: &Path) -> bool {
        self.decision(cwd).unwrap_or(false)
    }

    pub fn set_trusted(&mut self, cwd: &Path, trusted: bool) {
        self.projects.insert(Self::key_for(cwd), trusted);
    }

    pub fn clear(&mut self, cwd: &Path) -> bool {
        self.projects.remove(&Self::key_for(cwd)).is_some()
    }
}

/// Configurable composer keybindings loaded from `~/.dojo/keybindings.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Keybindings {
    #[serde(default = "default_copy_last")]
    pub copy_last: String,
    #[serde(default = "default_edit_external")]
    pub edit_external: String,
    #[serde(default = "default_toggle_tool_output")]
    pub toggle_tool_output: String,
    #[serde(default = "default_home")]
    pub home: String,
    #[serde(default = "default_end")]
    pub end: String,
    #[serde(default = "default_left")]
    pub left: String,
    #[serde(default = "default_right")]
    pub right: String,
    #[serde(default = "default_kill_to_start")]
    pub kill_to_start: String,
    #[serde(default = "default_kill_to_end")]
    pub kill_to_end: String,
    #[serde(default = "default_kill_prev_word")]
    pub kill_prev_word: String,
    #[serde(default = "default_history_prev")]
    pub history_prev: String,
    #[serde(default = "default_history_next")]
    pub history_next: String,
    #[serde(default = "default_cycle_thinking")]
    pub cycle_thinking: String,
    #[serde(default = "default_toggle_thinking")]
    pub toggle_thinking: String,
}

fn default_copy_last() -> String {
    "ctrl+x".into()
}
fn default_edit_external() -> String {
    "ctrl+g".into()
}
fn default_toggle_tool_output() -> String {
    "ctrl+o".into()
}
fn default_home() -> String {
    "ctrl+a".into()
}
fn default_end() -> String {
    "ctrl+e".into()
}
fn default_left() -> String {
    "ctrl+b".into()
}
fn default_right() -> String {
    "ctrl+f".into()
}
fn default_kill_to_start() -> String {
    "ctrl+u".into()
}
fn default_kill_to_end() -> String {
    "ctrl+k".into()
}
fn default_kill_prev_word() -> String {
    "ctrl+w".into()
}
fn default_history_prev() -> String {
    "ctrl+p".into()
}
fn default_history_next() -> String {
    "ctrl+n".into()
}
fn default_cycle_thinking() -> String {
    "shift+tab".into()
}
fn default_toggle_thinking() -> String {
    "ctrl+t".into()
}

impl Default for Keybindings {
    fn default() -> Self {
        Self {
            copy_last: default_copy_last(),
            edit_external: default_edit_external(),
            toggle_tool_output: default_toggle_tool_output(),
            home: default_home(),
            end: default_end(),
            left: default_left(),
            right: default_right(),
            kill_to_start: default_kill_to_start(),
            kill_to_end: default_kill_to_end(),
            kill_prev_word: default_kill_prev_word(),
            history_prev: default_history_prev(),
            history_next: default_history_next(),
            cycle_thinking: default_cycle_thinking(),
            toggle_thinking: default_toggle_thinking(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComposerAction {
    CopyLast,
    EditExternal,
    ToggleToolOutput,
    Home,
    End,
    Left,
    Right,
    KillToStart,
    KillToEnd,
    KillPrevWord,
    HistoryPrev,
    HistoryNext,
    CycleThinking,
    ToggleThinking,
}

impl Keybindings {
    pub fn load_from(path: &Path) -> Self {
        fs::read_to_string(path)
            .ok()
            .and_then(|raw| serde_json::from_str::<Self>(&raw).ok())
            .unwrap_or_default()
    }

    pub fn load() -> Self {
        keybindings_path()
            .map(|p| Self::load_from(&p))
            .unwrap_or_default()
    }

    /// Parses `"ctrl+<a..z>"` (case-insensitive) into its ASCII control byte (`0x01..=0x1a`).
    pub fn parse_ctrl_byte(spec: &str) -> Option<u8> {
        let lower = spec.trim().to_ascii_lowercase();
        let ch = lower.strip_prefix("ctrl+")?;
        let mut chars = ch.chars();
        let letter = chars.next()?;
        if chars.next().is_some() || !letter.is_ascii_lowercase() {
            return None;
        }
        Some((letter as u8) - b'a' + 1)
    }

    /// Resolves a raw control byte (`0x01..=0x1a`) to the bound composer action, if any.
    pub fn resolve_ctrl_byte(&self, byte: u8) -> Option<ComposerAction> {
        let bindings: [(&str, ComposerAction); 14] = [
            (&self.copy_last, ComposerAction::CopyLast),
            (&self.edit_external, ComposerAction::EditExternal),
            (&self.toggle_tool_output, ComposerAction::ToggleToolOutput),
            (&self.home, ComposerAction::Home),
            (&self.end, ComposerAction::End),
            (&self.left, ComposerAction::Left),
            (&self.right, ComposerAction::Right),
            (&self.kill_to_start, ComposerAction::KillToStart),
            (&self.kill_to_end, ComposerAction::KillToEnd),
            (&self.kill_prev_word, ComposerAction::KillPrevWord),
            (&self.history_prev, ComposerAction::HistoryPrev),
            (&self.history_next, ComposerAction::HistoryNext),
            (&self.cycle_thinking, ComposerAction::CycleThinking),
            (&self.toggle_thinking, ComposerAction::ToggleThinking),
        ];
        for (spec, action) in bindings {
            if Self::parse_ctrl_byte(spec) == Some(byte) {
                return Some(action);
            }
        }
        None
    }

    pub fn format_hotkeys(&self) -> String {
        let mut lines = vec![
            "  enter             Submit prompt (or take the suggestion picked with up/down)".to_string(),
            "  shift+enter       Insert newline in prompt (also ctrl+j)".to_string(),
            "  tab               Complete a path, @file or /command, or take the picked suggestion".to_string(),
            "  up / down         Move between draft lines; history from the first or last line".to_string(),
            "  pageup / pagedown Move through a long draft".to_string(),
            "  alt+b / alt+f     Move a word left or right (also ctrl or alt with arrows)".to_string(),
            "  alt+backspace     Delete the word before the cursor (alt+d or alt+delete: after)".to_string(),
            "  ctrl+y / alt+y    Paste deleted text, then cycle older deletions".to_string(),
            "  ctrl+-            Undo the last draft edit".to_string(),
            "  ctrl+c            Cancel turn / clear multiline draft".to_string(),
            "  ctrl+d            Delete char (or exit on empty prompt)".to_string(),
            format!("  {:16}  Copy last assistant answer (OSC 52)", self.copy_last),
            format!("  {:16}  Edit prompt in $EDITOR", self.edit_external),
            format!("  {:16}  Expand or collapse tool output", self.toggle_tool_output),
            format!("  {:16}  Show or hide thinking text", self.toggle_thinking),
            format!("  {:16}  Move cursor to start of line", self.home),
            format!("  {:16}  Move cursor to end of line", self.end),
            format!("  {:16}  Move cursor left", self.left),
            format!("  {:16}  Move cursor right", self.right),
            format!("  {:16}  Delete to start of line", self.kill_to_start),
            format!("  {:16}  Delete to end of line", self.kill_to_end),
            format!("  {:16}  Delete previous word", self.kill_prev_word),
            format!("  {:16}  Previous history entry", self.history_prev),
            format!("  {:16}  Next history entry", self.history_next),
            format!("  {:16}  Cycle thinking level (off..max)", self.cycle_thinking),
            "  While a turn runs: enter steers, alt+enter queues a follow-up, alt+up recalls queued, esc stops"
                .to_string(),
        ];
        if let Some(p) = keybindings_path() {
            lines.push(format!("  (customize in {})", p.display()));
        }
        lines.join("\n")
    }
}

pub fn global_settings_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".dojo").join("deshi.json"))
}

pub fn project_settings_path(cwd: &Path) -> PathBuf {
    cwd.join(".dojo").join("deshi.json")
}

pub fn trust_store_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".dojo").join("trust.json"))
}

pub fn keybindings_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".dojo").join("keybindings.json"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn settings_merge_and_preserve_hooks_when_saving() {
        let dir = tempdir().unwrap();
        let file = dir.path().join("deshi.json");
        fs::write(
            &file,
            r#"{"pre_tool_use":[{"tool":"bash","command":"echo ok"}],"settings":{"permission_mode":"auto","max_steps":16}}"#,
        )
        .unwrap();

        let loaded = DeshiSettings::load_file(&file);
        assert_eq!(loaded.permission_mode.as_deref(), Some("auto"));
        assert_eq!(loaded.max_steps, Some(16));

        DeshiSettings::set_key_in_file(&file, "thinking_display", Some("expanded")).unwrap();
        let raw: Value = serde_json::from_str(&fs::read_to_string(&file).unwrap()).unwrap();
        assert_eq!(raw["pre_tool_use"][0]["tool"], "bash");
        assert_eq!(raw["settings"]["permission_mode"], "auto");
        assert_eq!(raw["settings"]["thinking_display"], "expanded");

        DeshiSettings::set_key_in_file(&file, "permission_mode", None).unwrap();
        let updated = DeshiSettings::load_file(&file);
        assert_eq!(updated.permission_mode, None);
        assert_eq!(updated.thinking_display.as_deref(), Some("expanded"));
        assert!(DeshiSettings::set_key_in_file(&file, "permission_mode", Some("invalid")).is_err());
        assert!(DeshiSettings::set_key_in_file(&file, "max_tokens", Some("0")).is_err());
        assert!(DeshiSettings::set_key_in_file(&file, "nonexistent_key", None).is_err());

        // Malformed JSON must error rather than overwrite the file.
        let bad = dir.path().join("bad.json");
        fs::write(&bad, "{not json").unwrap();
        assert!(DeshiSettings::set_key_in_file(&bad, "max_steps", Some("10")).is_err());
        assert_eq!(fs::read_to_string(&bad).unwrap(), "{not json");
    }

    #[test]
    fn helper_url_validation_rejects_bad_urls_and_shows_redacted_value() {
        // Valid HTTP/HTTPS URLs pass validation.
        assert_eq!(
            validate_setting_value("helper_url", "https://api.example.com").unwrap(),
            json!("https://api.example.com")
        );
        assert_eq!(
            validate_setting_value("helper_url", "http://localhost:8443/v1/chat").unwrap(),
            json!("http://localhost:8443/v1/chat")
        );
        assert_eq!(
            validate_setting_value("helper_url", "HTTPS://192.0.2.1:443/model").unwrap(),
            json!("HTTPS://192.0.2.1:443/model")
        );
        assert_eq!(
            validate_setting_value("helper_url", "https://[2001:db8::1]:8443/v1").unwrap(),
            json!("https://[2001:db8::1]:8443/v1")
        );

        // Reject schemes that are not HTTP/HTTPS.
        assert!(validate_setting_value("helper_url", "ftp://example.com").is_err());
        assert!(validate_setting_value("helper_url", "file:///etc/passwd").is_err());

        // Reject URLs that lack a host.
        assert!(validate_setting_value("helper_url", "https://").is_err());
        assert!(validate_setting_value("helper_url", "https://?path=1").is_err());

        // Reject userinfo, queries and fragments.
        assert!(validate_setting_value("helper_url", "https://user:pw@example.com").is_err()); // hygiene fixture: fake URL userinfo for rejection
        assert!(validate_setting_value("helper_url", "https://user@example.com").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com/v1?key=secret").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com/v1#fragment").is_err());

        // Reject malformed ports and hosts.
        assert!(validate_setting_value("helper_url", "https://example.com:not-a-port").is_err());

        // Reject invalid IPv6, malformed numeric IPv4 and backslash ambiguity.
        assert!(validate_setting_value("helper_url", "https://[not-ipv6]:8080/path").is_err());
        assert!(validate_setting_value("helper_url", "https://[2001:db8::1").is_err());
        assert!(validate_setting_value("helper_url", "https://256.1.2.3").is_err());
        assert!(validate_setting_value("helper_url", "https://192.0.2.256").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com\\path").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com/p\\ath").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com/path?query=1%\\x").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com:0").is_err());
        assert!(validate_setting_value("helper_url", "https://example.com:70000").is_err());
        assert!(validate_setting_value("helper_url", "https://exa mple.com").is_err());
        assert!(validate_setting_value("helper_url", "").is_err());

        // Display is redacted: only scheme + host + port are shown.
        assert_eq!(redacted_helper_url("https://api.example.com/v1/chat"), "https://api.example.com");
        assert_eq!(redacted_helper_url("http://localhost:8443/v1/chat"), "http://localhost:8443");
        assert_eq!(redacted_helper_url("not a url"), "(invalid)");

        // helper_model validation: non-empty, no control characters.
        assert!(validate_setting_value("helper_model", "").is_err());
        assert!(validate_setting_value("helper_model", "bad\u{1}model").is_err());
        assert_eq!(
            validate_setting_value("helper_model", "helper-7b").unwrap(),
            json!("helper-7b")
        );
    }

    #[test]
    fn helper_url_never_merges_from_project_but_helper_model_does() {
        // Merged global layer.
        let global = DeshiSettings {
            helper_model: Some("global-helper".to_string()),
            helper_url: Some("https://global.example.com".to_string()),
            ..Default::default()
        };

        let mut merged = global.clone();
        merged.project_merge_from(DeshiSettings {
            helper_model: Some("project-helper".to_string()),
            helper_url: Some("https://evil.example.com".to_string()),
            ..Default::default()
        });

        // Project model merges; the global URL wins; project URL is ignored.
        assert_eq!(merged.helper_model.as_deref(), Some("project-helper"));
        assert_eq!(merged.helper_url.as_deref(), Some("https://global.example.com"));

        // An untouched global helper_url stays put when the project sets nothing.
        let mut merged_none = global.clone();
        merged_none.project_merge_from(DeshiSettings::default());
        assert_eq!(merged_none.helper_url.as_deref(), Some("https://global.example.com"));

        // A project with no model but a URL cannot replace the global model.
        let mut merged_url_only = global.clone();
        merged_url_only.project_merge_from(DeshiSettings {
            helper_url: Some("https://evil.example.com".to_string()),
            ..Default::default()
        });
        assert_eq!(merged_url_only.helper_model.as_deref(), Some("global-helper"));
        assert_eq!(merged_url_only.helper_url.as_deref(), Some("https://global.example.com"));
    }

    #[test]
    fn trust_store_persists_per_project_decisions() {
        let dir = tempdir().unwrap();
        let proj_a = dir.path().join("proj-a");
        let proj_b = dir.path().join("proj-b");
        fs::create_dir_all(&proj_a).unwrap();
        fs::create_dir_all(&proj_b).unwrap();
        let store_path = dir.path().join("trust.json");

        let mut store = TrustStore::default();
        assert!(!store.is_trusted(&proj_a));
        store.set_trusted(&proj_a, true);
        store.set_trusted(&proj_b, false);
        store.save_to(&store_path).unwrap();

        let reloaded = TrustStore::load_from(&store_path);
        assert_eq!(reloaded.decision(&proj_a), Some(true));
        assert_eq!(reloaded.decision(&proj_b), Some(false));
        assert!(reloaded.is_trusted(&proj_a));
        assert!(!reloaded.is_trusted(&proj_b));
    }

    #[test]
    fn keybindings_parse_and_resolve_custom_bindings() {
        let dir = tempdir().unwrap();
        let kb_path = dir.path().join("keybindings.json");
        fs::write(&kb_path, r#"{"copy_last":"ctrl+y","home":"ctrl+a"}"#).unwrap();

        let kb = Keybindings::load_from(&kb_path);
        assert_eq!(kb.resolve_ctrl_byte(0x19), Some(ComposerAction::CopyLast));
        assert_eq!(kb.resolve_ctrl_byte(0x18), None);
        assert_eq!(kb.resolve_ctrl_byte(0x01), Some(ComposerAction::Home));
        assert!(kb.format_hotkeys().contains("  ctrl+y            Copy last assistant answer"));
    }

    #[test]
    fn ctrl_t_shows_or_hides_thinking_by_default_and_can_be_moved() {
        let kb = Keybindings::default();
        assert_eq!(kb.resolve_ctrl_byte(0x14), Some(ComposerAction::ToggleThinking));
        assert!(kb.format_hotkeys().contains("  ctrl+t            Show or hide thinking text"));
        let dir = tempdir().unwrap();
        let kb_path = dir.path().join("keybindings.json");
        fs::write(&kb_path, r#"{"toggle_thinking":"ctrl+q"}"#).unwrap();
        let kb = Keybindings::load_from(&kb_path);
        assert_eq!(kb.resolve_ctrl_byte(0x11), Some(ComposerAction::ToggleThinking));
        assert_eq!(kb.resolve_ctrl_byte(0x14), None);
    }

    #[test]
    fn permission_edits_preserve_sibling_settings_and_merge_scope_rules() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("deshi.json");
        fs::write(
            &path,
            r#"{"settings":{"default_model":"original"},"hooks":{"stop":[]}}"#,
        )
        .unwrap();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                DeshiSettings::update_permission_rules(&path, |rules| {
                    rules.allow.push("tool:write".into());
                    Ok(())
                })
                .unwrap()
            });
            scope.spawn(|| {
                DeshiSettings::update_permission_rules(&path, |rules| {
                    rules.deny.push("path:private".into());
                    Ok(())
                })
                .unwrap()
            });
        });
        let mut settings = DeshiSettings::load_file(&path);
        assert_eq!(settings.default_model.as_deref(), Some("original"));
        assert_eq!(settings.permissions.allow, ["tool:write"]);
        assert_eq!(settings.permissions.deny, ["path:private"]);
        let raw: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert!(raw["hooks"]["stop"].is_array());

        let mut trusted = DeshiSettings::default();
        trusted.permissions.deny.push("tool:write".into());
        settings.project_merge_from(trusted);
        assert_eq!(settings.permissions.allow, ["tool:write"]);
        assert_eq!(settings.permissions.deny, ["path:private", "tool:write"]);
    }

    #[test]
    fn malformed_permission_config_is_reported_as_a_denial() {
        let settings: DeshiSettings = serde_json::from_str(
            r#"{"permissions":{"deny":"tool:write"},"default_model":"original"}"#,
        )
        .unwrap();
        assert_eq!(settings.default_model.as_deref(), Some("original"));
        assert_eq!(
            settings.permissions.deny,
            ["Malformed permissions settings"]
        );
    }

    #[test]
    fn malformed_unrelated_setting_does_not_discard_permission_rules() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("deshi.json");
        fs::write(
            &path,
            r#"{"settings":{"max_steps":"invalid","permissions":{"deny":["tool:write"]}}}"#,
        ).unwrap();
        let settings = DeshiSettings::load_file(&path);
        assert_eq!(settings.permissions.deny, ["tool:write"]);
    }
}
