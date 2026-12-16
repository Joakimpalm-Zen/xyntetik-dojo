//! Health & configuration diagnostics (`deshi doctor` and `/doctor`).
//!
//! Reports Runner URL & capabilities, active model & served context window,
//! soft context & output limit, KV-pinning support, MCP server status, loaded
//! hook & skill files (including any parse failures), settings/trust state,
//! and live Dojo bus connectivity.

use crate::config::Cli;
use crate::context::{build_frozen_system_prompt, effective_soft_context};
use crate::dojo::DojoBus;
use crate::hooks::HooksConfig;
use crate::mcp::{McpConfigFile, McpManager, McpServerSpec};
use crate::memory::MemoryStore;
use crate::runner::{DEFAULT_CONTEXT_WINDOW, DEFAULT_MAX_OUTPUT, RunnerClient, ServerInfo};
use crate::settings::{
    DeshiSettings, Keybindings, TrustStore, global_settings_path, keybindings_path,
    project_settings_path,
};
use crate::skills::ResourcePack;
use crate::ui::Theme;
use serde::Serialize;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CheckStatus {
    Ok,
    Warn,
    Error,
    Skipped,
}

#[derive(Debug, Clone, Serialize)]
pub struct FileCheck {
    pub path: String,
    pub status: CheckStatus,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct McpServerCheck {
    pub name: String,
    pub source: String,
    pub status: CheckStatus,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct RunnerCheck {
    pub url: String,
    pub reachable: bool,
    pub backend: String,
    pub error: Option<String>,
    pub model: Option<String>,
    pub available_models: Vec<String>,
    pub context_window: u32,
    pub soft_context: u32,
    pub max_tokens: u32,
    pub pin_context_supported: bool,
    pub pin_context_enabled: bool,
    pub pinned_context_active: bool,
    pub pinned_context_tokens: Option<u64>,
    pub loop_guard_supported: bool,
    pub cancel_request_supported: bool,
    pub request_telemetry_supported: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct DojoCheck {
    pub configured: bool,
    pub url: String,
    pub status: CheckStatus,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct DoctorReport {
    pub cwd: String,
    pub project_trusted: bool,
    pub trust_source: String,
    pub runner: RunnerCheck,
    pub config_files: Vec<FileCheck>,
    pub context_files: Vec<String>,
    pub mcp_configs: Vec<FileCheck>,
    pub mcp_servers: Vec<McpServerCheck>,
    pub hook_files: Vec<FileCheck>,
    pub skill_files: Vec<FileCheck>,
    pub prompt_files: Vec<FileCheck>,
    pub memory: FileCheck,
    pub dojo: DojoCheck,
}

impl DoctorReport {
    pub fn error_count(&self) -> usize {
        let mut n = 0usize;
        if !self.runner.reachable || self.runner.error.is_some() {
            n += 1;
        }
        n += self
            .config_files
            .iter()
            .filter(|f| f.status == CheckStatus::Error)
            .count();
        n += self
            .mcp_configs
            .iter()
            .filter(|f| f.status == CheckStatus::Error)
            .count();
        n += self
            .mcp_servers
            .iter()
            .filter(|s| s.status == CheckStatus::Error)
            .count();
        n += self
            .hook_files
            .iter()
            .filter(|f| f.status == CheckStatus::Error)
            .count();
        n += self
            .skill_files
            .iter()
            .filter(|f| f.status == CheckStatus::Error)
            .count();
        n += self
            .prompt_files
            .iter()
            .filter(|f| f.status == CheckStatus::Error)
            .count();
        if self.memory.status == CheckStatus::Error {
            n += 1;
        }
        if self.dojo.status == CheckStatus::Error {
            n += 1;
        }
        n
    }

    pub fn warning_count(&self) -> usize {
        let mut n = 0usize;
        n += self
            .config_files
            .iter()
            .filter(|f| f.status == CheckStatus::Warn)
            .count();
        n += self
            .mcp_configs
            .iter()
            .filter(|f| f.status == CheckStatus::Warn)
            .count();
        n += self
            .mcp_servers
            .iter()
            .filter(|s| s.status == CheckStatus::Warn)
            .count();
        n += self
            .hook_files
            .iter()
            .filter(|f| f.status == CheckStatus::Warn)
            .count();
        n += self
            .skill_files
            .iter()
            .filter(|f| f.status == CheckStatus::Warn)
            .count();
        n += self
            .prompt_files
            .iter()
            .filter(|f| f.status == CheckStatus::Warn)
            .count();
        if self.memory.status == CheckStatus::Warn {
            n += 1;
        }
        if self.dojo.status == CheckStatus::Warn {
            n += 1;
        }
        n
    }

    pub fn has_errors(&self) -> bool {
        self.error_count() > 0
    }
}

/// Live session parameters passed into [`run_doctor_for_session`] by `/doctor`.
pub struct LiveDoctorContext<'a> {
    pub cwd: &'a Path,
    pub project_trusted: bool,
    pub trust_source: &'a str,
    pub client: &'a RunnerClient,
    pub model: &'a str,
    pub is_runner: bool,
    pub context_window: u32,
    pub soft_context: u32,
    pub max_tokens: u32,
    pub pin_context_enabled: bool,
    pub pinned_context_active: bool,
    pub pinned_context_tokens: Option<u64>,
    pub context_files: &'a [String],
    pub mcp: &'a McpManager,
    pub no_mcp: bool,
    pub mcp_configs: &'a [PathBuf],
    pub explicit_hooks_config: Option<&'a Path>,
    pub no_skills: bool,
    pub extra_skills: &'a [PathBuf],
    pub no_prompt_templates: bool,
    pub extra_prompt_templates: &'a [PathBuf],
    pub memory: Option<&'a MemoryStore>,
    pub dojo: &'a DojoBus,
}

/// Runs full standalone diagnostics for `deshi doctor`.
pub async fn run_doctor_cli(cli: &Cli) -> DoctorReport {
    let cwd = match &cli.cwd {
        Some(p) => p.canonicalize().unwrap_or_else(|_| p.clone()),
        None => std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")),
    };
    let trust_store = TrustStore::load();
    let (project_trusted, trust_source) = if cli.no_approve {
        (false, "--no-approve".to_string())
    } else if cli.approve {
        (true, "--approve".to_string())
    } else {
        match trust_store.decision(&cwd) {
            Some(true) => (true, "saved ~/.dojo/trust.json (trusted)".to_string()),
            Some(false) => (false, "saved ~/.dojo/trust.json (untrusted)".to_string()),
            None => (false, "default (untrusted)".to_string()),
        }
    };

    let settings = DeshiSettings::load(&cwd, project_trusted);
    let client = RunnerClient::new(&cli.base_url, &cli.api_key);
    let dojo = DojoBus::new(cli.dojo_token.clone(), cli.dojo_port);

    let (runner_check, _caps) = inspect_runner_from_cli(cli, &settings, &client).await;
    let config_files = inspect_config_files(&cwd, project_trusted);
    let (_, context_files) = build_frozen_system_prompt(
        &cwd,
        !cli.no_context_files,
        dojo.is_enabled(),
        None,
        cli.append_system_prompt.as_deref(),
    );

    let (mcp_configs, mut mcp_servers, specs_to_connect) =
        inspect_mcp_configs(&cwd, &cli.mcp_configs, project_trusted, cli.no_mcp);
    if !cli.no_mcp {
        for (name, source, spec) in specs_to_connect {
            let mut tmp_mgr = McpManager::default();
            match tmp_mgr.connect_server(&name, &spec, &cwd).await {
                Ok(()) => {
                    let count = tmp_mgr.tool_count();
                    tmp_mgr.shutdown().await;
                    mcp_servers.push(McpServerCheck {
                        name,
                        source,
                        status: CheckStatus::Ok,
                        detail: format!("connected ({count} tool(s))"),
                    });
                }
                Err(e) => {
                    mcp_servers.push(McpServerCheck {
                        name,
                        source,
                        status: CheckStatus::Error,
                        detail: format!("failed to connect: {e}"),
                    });
                }
            }
        }
    }

    let hook_files = inspect_hook_files(&cwd, cli.hooks_config.as_deref(), project_trusted);
    let (skill_files, prompt_files) = inspect_skills_and_prompts(
        &cwd,
        !cli.no_skills,
        &cli.skills,
        !cli.no_prompt_templates,
        &cli.prompt_templates,
    );
    let memory_check = if cli.no_memory {
        FileCheck {
            path: "(disabled)".into(),
            status: CheckStatus::Skipped,
            detail: "disabled via --no-memory".into(),
        }
    } else {
        match MemoryStore::for_project(&cwd, cli.memory_dir.as_deref(), cli.dojo_pane.clone(), Vec::new()) {
            Ok(store) => inspect_memory(&store),
            Err(e) => FileCheck {
                path: "(unresolved)".into(),
                status: CheckStatus::Warn,
                detail: format!("could not resolve memory directory: {e}"),
            },
        }
    };
    let dojo_check = inspect_dojo(&dojo).await;

    DoctorReport {
        cwd: cwd.display().to_string(),
        project_trusted,
        trust_source,
        runner: runner_check,
        config_files,
        context_files,
        mcp_configs,
        mcp_servers,
        hook_files,
        skill_files,
        prompt_files,
        memory: memory_check,
        dojo: dojo_check,
    }
}

/// Runs diagnostics against an already-initialized [`crate::agent::Agent`] for `/doctor`.
pub async fn run_doctor_for_session(ctx: LiveDoctorContext<'_>) -> DoctorReport {
    let discovered = ctx.client.discover().await;
    let runner_check = match discovered {
        Ok(caps) => RunnerCheck {
            url: ctx.client.base_url().to_string(),
            reachable: true,
            backend: if ctx.is_runner || caps.is_runner {
                "Xyntetik Runner".into()
            } else {
                "OpenAI-compatible / vLLM".into()
            },
            error: None,
            model: Some(ctx.model.to_string()),
            available_models: caps.models.iter().map(|m| m.id.clone()).collect(),
            context_window: ctx.context_window,
            soft_context: ctx.soft_context,
            max_tokens: ctx.max_tokens,
            pin_context_supported: ctx.is_runner || caps.is_runner,
            pin_context_enabled: ctx.pin_context_enabled,
            pinned_context_active: ctx.pinned_context_active,
            pinned_context_tokens: ctx.pinned_context_tokens,
            loop_guard_supported: ctx.is_runner || caps.is_runner,
            cancel_request_supported: ctx.is_runner || caps.is_runner,
            request_telemetry_supported: caps.request_telemetry,
        },
        Err(e) => RunnerCheck {
            url: ctx.client.base_url().to_string(),
            reachable: false,
            backend: if ctx.is_runner {
                "Xyntetik Runner".into()
            } else {
                "OpenAI-compatible / vLLM".into()
            },
            error: Some(e.to_string()),
            model: Some(ctx.model.to_string()),
            available_models: Vec::new(),
            context_window: ctx.context_window,
            soft_context: ctx.soft_context,
            max_tokens: ctx.max_tokens,
            pin_context_supported: ctx.pin_context_enabled,
            pin_context_enabled: ctx.pin_context_enabled,
            pinned_context_active: ctx.pinned_context_active,
            pinned_context_tokens: ctx.pinned_context_tokens,
            loop_guard_supported: ctx.is_runner,
            cancel_request_supported: ctx.is_runner,
            request_telemetry_supported: ctx.is_runner,
        },
    };

    let config_files = inspect_config_files(ctx.cwd, ctx.project_trusted);
    let (mcp_configs, mut mcp_servers, configured_specs) =
        inspect_mcp_configs(ctx.cwd, ctx.mcp_configs, ctx.project_trusted, ctx.no_mcp);

    if !ctx.no_mcp {
        let live_names = ctx.mcp.server_names();
        let defs = ctx.mcp.tool_definitions();
        for (name, source, _) in configured_specs {
            if live_names.contains(&name) {
                let prefix = format!("[MCP {name}] ");
                let count = defs
                    .iter()
                    .filter(|d| d.function.description.starts_with(&prefix))
                    .count();
                mcp_servers.push(McpServerCheck {
                    name,
                    source,
                    status: CheckStatus::Ok,
                    detail: format!("connected ({count} tool(s))"),
                });
            } else {
                let warn_detail = ctx
                    .mcp
                    .warnings
                    .iter()
                    .find(|w| w.contains(&format!("'{name}'")))
                    .cloned()
                    .unwrap_or_else(|| "not connected".to_string());
                mcp_servers.push(McpServerCheck {
                    name,
                    source,
                    status: CheckStatus::Error,
                    detail: warn_detail,
                });
            }
        }
    }

    let hook_files = inspect_hook_files(ctx.cwd, ctx.explicit_hooks_config, ctx.project_trusted);
    let (skill_files, prompt_files) = inspect_skills_and_prompts(
        ctx.cwd,
        !ctx.no_skills,
        ctx.extra_skills,
        !ctx.no_prompt_templates,
        ctx.extra_prompt_templates,
    );
    let memory_check = match ctx.memory {
        Some(store) => inspect_memory(store),
        None => FileCheck {
            path: "(disabled)".into(),
            status: CheckStatus::Skipped,
            detail: "disabled via --no-memory".into(),
        },
    };
    let dojo_check = inspect_dojo(ctx.dojo).await;

    DoctorReport {
        cwd: ctx.cwd.display().to_string(),
        project_trusted: ctx.project_trusted,
        trust_source: ctx.trust_source.to_string(),
        runner: runner_check,
        config_files,
        context_files: ctx.context_files.to_vec(),
        mcp_configs,
        mcp_servers,
        hook_files,
        skill_files,
        prompt_files,
        memory: memory_check,
        dojo: dojo_check,
    }
}

async fn inspect_runner_from_cli(
    cli: &Cli,
    settings: &DeshiSettings,
    client: &RunnerClient,
) -> (RunnerCheck, Option<ServerInfo>) {
    let soft_override = cli.soft_context.or(settings.soft_context);
    match client.discover().await {
        Ok(caps) => {
            let preferred = cli
                .model
                .clone()
                .or_else(|| settings.default_model.clone());
            let selected = match &preferred {
                Some(m) => caps.models.iter().find(|d| d.id == *m),
                None => caps.models.first(),
            };
            let available_models: Vec<String> = caps.models.iter().map(|m| m.id.clone()).collect();
            let model_error = if caps.models.is_empty() {
                Some("Server is reachable, but reported no available models.".to_string())
            } else if let Some(req_model) = &preferred {
                if selected.is_none() {
                    Some(format!(
                        "Requested model '{}' is not available on server (available: {}).",
                        req_model,
                        available_models.join(", ")
                    ))
                } else {
                    None
                }
            } else {
                None
            };
            let model_name = selected.map(|m| m.id.clone()).or(preferred);
            let context_window = cli
                .context_window
                .or_else(|| selected.map(|m| m.context_window))
                .unwrap_or(DEFAULT_CONTEXT_WINDOW);
            let soft_context = effective_soft_context(context_window, soft_override);
            let discovered_max = selected
                .map(|m| m.max_tokens)
                .unwrap_or(DEFAULT_MAX_OUTPUT);
            let max_tokens = cli
                .max_tokens
                .or(settings.max_tokens)
                .unwrap_or(discovered_max)
                .min(context_window / 2)
                .max(256);
            let pin_setting = !cli.no_pin_context && settings.pin_context.unwrap_or(cli.pin_context);
            let pin_enabled = caps.is_runner && pin_setting;
            let check = RunnerCheck {
                url: client.base_url().to_string(),
                reachable: true,
                backend: if caps.is_runner {
                    "Xyntetik Runner".into()
                } else {
                    "OpenAI-compatible / vLLM".into()
                },
                error: model_error,
                model: model_name,
                available_models,
                context_window,
                soft_context,
                max_tokens,
                pin_context_supported: caps.is_runner,
                pin_context_enabled: pin_enabled,
                pinned_context_active: false,
                pinned_context_tokens: None,
                loop_guard_supported: caps.is_runner,
                cancel_request_supported: caps.is_runner,
                request_telemetry_supported: caps.request_telemetry,
            };
            (check, Some(caps))
        }
        Err(e) => {
            let context_window = cli.context_window.unwrap_or(DEFAULT_CONTEXT_WINDOW);
            let soft_context = effective_soft_context(context_window, soft_override);
            let max_tokens = cli
                .max_tokens
                .or(settings.max_tokens)
                .unwrap_or(DEFAULT_MAX_OUTPUT)
                .min(context_window / 2)
                .max(256);
            let check = RunnerCheck {
                url: client.base_url().to_string(),
                reachable: false,
                backend: "unreachable".into(),
                error: Some(e.to_string()),
                model: cli.model.clone().or_else(|| settings.default_model.clone()),
                available_models: Vec::new(),
                context_window,
                soft_context,
                max_tokens,
                pin_context_supported: false,
                pin_context_enabled: false,
                pinned_context_active: false,
                pinned_context_tokens: None,
                loop_guard_supported: false,
                cancel_request_supported: false,
                request_telemetry_supported: false,
            };
            (check, None)
        }
    }
}

fn inspect_config_files(cwd: &Path, project_trusted: bool) -> Vec<FileCheck> {
    let mut out = Vec::new();
    if let Some(p) = global_settings_path() {
        out.push(check_json_file::<DeshiSettings>(&p, "global settings", true));
    }
    let proj = project_settings_path(cwd);
    if proj.exists() {
        if project_trusted {
            out.push(check_json_file::<DeshiSettings>(&proj, "project settings", true));
        } else {
            out.push(FileCheck {
                path: proj.display().to_string(),
                status: CheckStatus::Warn,
                detail: "present but ignored (project untrusted; run `/trust on` or `--approve`)".into(),
            });
        }
    }
    if let Some(kp) = keybindings_path() {
        if kp.exists() {
            out.push(check_json_file::<Keybindings>(&kp, "keybindings", true));
        }
    }
    out
}

fn check_json_file<T: serde::de::DeserializeOwned>(
    path: &Path,
    label: &str,
    allow_missing: bool,
) -> FileCheck {
    if !path.exists() {
        return FileCheck {
            path: path.display().to_string(),
            status: if allow_missing {
                CheckStatus::Skipped
            } else {
                CheckStatus::Error
            },
            detail: format!("{label} not present (using defaults)"),
        };
    }
    match fs::read_to_string(path) {
        Ok(raw) => match serde_json::from_str::<T>(&raw) {
            Ok(_) => FileCheck {
                path: path.display().to_string(),
                status: CheckStatus::Ok,
                detail: format!("{label} loaded"),
            },
            Err(e) => FileCheck {
                path: path.display().to_string(),
                status: CheckStatus::Error,
                detail: format!("{label} failed to parse: {e}"),
            },
        },
        Err(e) => FileCheck {
            path: path.display().to_string(),
            status: CheckStatus::Error,
            detail: format!("{label} unreadable: {e}"),
        },
    }
}

fn inspect_mcp_configs(
    cwd: &Path,
    extra_paths: &[PathBuf],
    project_trusted: bool,
    no_mcp: bool,
) -> (
    Vec<FileCheck>,
    Vec<McpServerCheck>,
    Vec<(String, String, McpServerSpec)>,
) {
    let mut file_checks = Vec::new();
    let mut skipped_servers = Vec::new();
    let mut merged: BTreeMap<String, (String, McpServerSpec)> = BTreeMap::new();

    let mut candidates: Vec<(PathBuf, bool, bool)> = Vec::new();
    if let Some(home) = dirs::home_dir() {
        candidates.push((home.join(".dojo").join("mcp.json"), true, false));
    }
    candidates.push((cwd.join(".dojo").join("mcp.json"), project_trusted, false));
    for p in extra_paths {
        candidates.push((p.clone(), true, true));
    }

    for (path, trusted, explicit) in candidates {
        if !path.exists() {
            if explicit {
                file_checks.push(FileCheck {
                    path: path.display().to_string(),
                    status: CheckStatus::Error,
                    detail: "explicit --mcp-config file not found".into(),
                });
            }
            continue;
        }
        let raw = match fs::read_to_string(&path) {
            Ok(r) => r,
            Err(e) => {
                file_checks.push(FileCheck {
                    path: path.display().to_string(),
                    status: CheckStatus::Error,
                    detail: format!("failed to read MCP config: {e}"),
                });
                continue;
            }
        };
        let cfg = match serde_json::from_str::<McpConfigFile>(&raw) {
            Ok(c) => c,
            Err(e) => {
                file_checks.push(FileCheck {
                    path: path.display().to_string(),
                    status: CheckStatus::Error,
                    detail: format!("MCP config failed to parse: {e}"),
                });
                continue;
            }
        };
        if !trusted {
            file_checks.push(FileCheck {
                path: path.display().to_string(),
                status: CheckStatus::Warn,
                detail: format!(
                    "{} server(s) ignored (project untrusted)",
                    cfg.mcp_servers.len()
                ),
            });
            for name in cfg.mcp_servers.keys() {
                skipped_servers.push(McpServerCheck {
                    name: name.clone(),
                    source: path.display().to_string(),
                    status: CheckStatus::Warn,
                    detail: "skipped (project untrusted)".into(),
                });
            }
            continue;
        }
        if no_mcp {
            file_checks.push(FileCheck {
                path: path.display().to_string(),
                status: CheckStatus::Skipped,
                detail: format!("{} server(s) skipped (--no-mcp)", cfg.mcp_servers.len()),
            });
            continue;
        }
        file_checks.push(FileCheck {
            path: path.display().to_string(),
            status: CheckStatus::Ok,
            detail: format!("loaded ({} server(s))", cfg.mcp_servers.len()),
        });
        let src = path.display().to_string();
        for (name, spec) in cfg.mcp_servers {
            merged.insert(name, (src.clone(), spec));
        }
    }

    let specs = merged
        .into_iter()
        .map(|(name, (src, spec))| (name, src, spec))
        .collect();
    (file_checks, skipped_servers, specs)
}

fn inspect_hook_files(
    cwd: &Path,
    explicit: Option<&Path>,
    project_trusted: bool,
) -> Vec<FileCheck> {
    let mut candidates: Vec<(PathBuf, bool, bool)> = Vec::new();
    if let Some(home) = dirs::home_dir() {
        candidates.push((home.join(".dojo").join("harness.json"), true, false));
        candidates.push((home.join(".dojo").join("deshi.json"), true, false));
    }
    candidates.push((cwd.join(".dojo").join("harness.json"), project_trusted, false));
    candidates.push((cwd.join(".dojo").join("deshi.json"), project_trusted, false));
    if let Some(p) = explicit {
        candidates.push((p.to_path_buf(), true, true));
    }

    let mut out = Vec::new();
    for (path, trusted, is_explicit) in candidates {
        if !path.exists() {
            if is_explicit {
                out.push(FileCheck {
                    path: path.display().to_string(),
                    status: CheckStatus::Error,
                    detail: "explicit --hooks-config file not found".into(),
                });
            }
            continue;
        }
        if !trusted {
            out.push(FileCheck {
                path: path.display().to_string(),
                status: CheckStatus::Warn,
                detail: "ignored (project untrusted)".into(),
            });
            continue;
        }
        match fs::read_to_string(&path) {
            Ok(raw) => match serde_json::from_str::<HooksConfig>(&raw) {
                Ok(cfg) => {
                    let pre = cfg.pre_tool_use.len();
                    let post = cfg.post_tool_use.len();
                    if pre > 0 || post > 0 || is_explicit {
                        out.push(FileCheck {
                            path: path.display().to_string(),
                            status: CheckStatus::Ok,
                            detail: format!("loaded ({pre} PreToolUse, {post} PostToolUse)"),
                        });
                    }
                }
                Err(e) => out.push(FileCheck {
                    path: path.display().to_string(),
                    status: CheckStatus::Error,
                    detail: format!("failed to parse hooks: {e}"),
                }),
            },
            Err(e) => out.push(FileCheck {
                path: path.display().to_string(),
                status: CheckStatus::Error,
                detail: format!("failed to read hooks file: {e}"),
            }),
        }
    }
    out
}

fn inspect_skills_and_prompts(
    cwd: &Path,
    load_skills: bool,
    extra_skill_paths: &[PathBuf],
    load_prompts: bool,
    extra_prompt_paths: &[PathBuf],
) -> (Vec<FileCheck>, Vec<FileCheck>) {
    let pack = ResourcePack::discover_with_prompts(
        cwd,
        load_skills,
        extra_skill_paths,
        load_prompts,
        extra_prompt_paths,
    );
    let mut skill_checks = Vec::new();
    let mut prompt_checks = Vec::new();

    if !load_skills {
        skill_checks.push(FileCheck {
            path: "(disabled)".into(),
            status: CheckStatus::Skipped,
            detail: "skills disabled via --no-skills".into(),
        });
    } else {
        for skill in pack.skills.values() {
            let (status, detail) =
                validate_loaded_markdown(&skill.path, "skill", &skill.body, || {
                    format!("skill '{}' ({})", skill.name, skill.description)
                });
            skill_checks.push(FileCheck {
                path: skill.path.display().to_string(),
                status,
                detail,
            });
        }

        let mut skill_dirs = Vec::new();
        if let Some(home) = dirs::home_dir() {
            skill_dirs.push(home.join(".dojo").join("skills"));
            skill_dirs.push(home.join(".claude").join("skills"));
        }
        skill_dirs.push(cwd.join(".dojo").join("skills"));
        skill_dirs.push(cwd.join(".claude").join("skills"));

        for p in extra_skill_paths {
            if !p.exists() {
                skill_checks.push(FileCheck {
                    path: p.display().to_string(),
                    status: CheckStatus::Error,
                    detail: "explicit --skill path does not exist".into(),
                });
            } else if p.is_file() {
                check_markdown_candidate(p, "skill", &mut skill_checks);
            } else {
                skill_dirs.push(p.clone());
            }
        }

        for dir in skill_dirs {
            let Ok(entries) = fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let p = entry.path();
                let candidate = if p.is_dir() {
                    let s = p.join("SKILL.md");
                    if s.exists() { Some(s) } else { None }
                } else if p.extension().and_then(|e| e.to_str()) == Some("md") {
                    Some(p)
                } else {
                    None
                };
                if let Some(c) = candidate {
                    check_markdown_candidate(&c, "skill", &mut skill_checks);
                }
            }
        }
    }

    if !load_prompts {
        prompt_checks.push(FileCheck {
            path: "(disabled)".into(),
            status: CheckStatus::Skipped,
            detail: "prompt templates disabled via --no-prompt-templates".into(),
        });
    } else {
        for prompt in pack.prompts.values() {
            let (status, detail) =
                validate_loaded_markdown(&prompt.path, "prompt", &prompt.body, || {
                    format!("prompt '/{}' ({})", prompt.name, prompt.description)
                });
            prompt_checks.push(FileCheck {
                path: prompt.path.display().to_string(),
                status,
                detail,
            });
        }

        let mut prompt_dirs = Vec::new();
        if let Some(home) = dirs::home_dir() {
            prompt_dirs.push(home.join(".dojo").join("prompts"));
        }
        prompt_dirs.push(cwd.join(".dojo").join("prompts"));

        for p in extra_prompt_paths {
            if !p.exists() {
                prompt_checks.push(FileCheck {
                    path: p.display().to_string(),
                    status: CheckStatus::Error,
                    detail: "explicit --prompt-template path does not exist".into(),
                });
            } else if p.is_file() {
                check_markdown_candidate(p, "prompt", &mut prompt_checks);
            } else {
                prompt_dirs.push(p.clone());
            }
        }

        for dir in prompt_dirs {
            let Ok(entries) = fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let p = entry.path();
                if p.is_file() && p.extension().and_then(|e| e.to_str()) == Some("md") {
                    check_markdown_candidate(&p, "prompt", &mut prompt_checks);
                }
            }
        }
    }

    (skill_checks, prompt_checks)
}

fn validate_loaded_markdown<F: FnOnce() -> String>(
    path: &Path,
    kind: &str,
    body: &str,
    ok_detail: F,
) -> (CheckStatus, String) {
    if let Ok(raw) = fs::read_to_string(path) {
        if raw.trim().is_empty() {
            return (
                CheckStatus::Error,
                format!("{kind} file is empty (no content)"),
            );
        }
        if (raw.starts_with("---\n") || raw.starts_with("---\r\n"))
            && !raw[4..].contains("\n---")
        {
            return (
                CheckStatus::Error,
                format!("{kind} file has unterminated YAML frontmatter"),
            );
        }
    }
    if body.trim().is_empty() {
        return (
            CheckStatus::Error,
            format!("{kind} file has empty body"),
        );
    }
    (CheckStatus::Ok, ok_detail())
}

fn check_markdown_candidate(path: &Path, kind: &str, out: &mut Vec<FileCheck>) {
    let key = path.display().to_string();
    if out.iter().any(|c| c.path == key) {
        return;
    }
    match fs::read_to_string(path) {
        Ok(raw) => {
            if raw.trim().is_empty() {
                out.push(FileCheck {
                    path: key,
                    status: CheckStatus::Error,
                    detail: format!("{kind} file is empty (failed to load)"),
                });
            } else if raw.starts_with("---\n") && raw[4..].find("\n---").is_none() {
                out.push(FileCheck {
                    path: key,
                    status: CheckStatus::Error,
                    detail: format!("{kind} file has unterminated YAML frontmatter"),
                });
            } else {
                out.push(FileCheck {
                    path: key,
                    status: CheckStatus::Error,
                    detail: format!("{kind} file failed to parse"),
                });
            }
        }
        Err(e) => out.push(FileCheck {
            path: key,
            status: CheckStatus::Error,
            detail: format!("{kind} file unreadable: {e}"),
        }),
    }
}

fn inspect_memory(store: &MemoryStore) -> FileCheck {
    let path = store.dir.display().to_string();
    let pane_note = store
        .dojo_pane
        .as_deref()
        .map(|p| format!(" (pane: {p})"))
        .unwrap_or_default();
    if !store.dir.exists() {
        return FileCheck {
            path,
            status: CheckStatus::Ok,
            detail: format!("ready (0 memories yet; will initialize on first save){pane_note}"),
        };
    }
    let (entries, warnings) = store.list_with_warnings();
    if !warnings.is_empty() {
        FileCheck {
            path,
            status: CheckStatus::Warn,
            detail: format!(
                "{} memory file(s), {} parse warning(s): {}{pane_note}",
                entries.len(),
                warnings.len(),
                warnings.join("; ")
            ),
        }
    } else {
        FileCheck {
            path,
            status: CheckStatus::Ok,
            detail: format!("{} memory file(s) indexed in MEMORY.md{pane_note}", entries.len()),
        }
    }
}

async fn inspect_dojo(dojo: &DojoBus) -> DojoCheck {
    let url = dojo.base_url().to_string();
    if !dojo.is_enabled() {
        return DojoCheck {
            configured: false,
            url,
            status: CheckStatus::Skipped,
            detail: "not configured (DOJO_TOKEN unset; standalone mode)".into(),
        };
    }
    match dojo.call_bus("panes", json!({})).await {
        Ok(val) => {
            let pane_count = val
                .get("panes")
                .and_then(|p| p.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            DojoCheck {
                configured: true,
                url,
                status: CheckStatus::Ok,
                detail: format!("connected ({pane_count} pane(s) visible)"),
            }
        }
        Err(e) => DojoCheck {
            configured: true,
            url,
            status: CheckStatus::Error,
            detail: format!("connection failed: {e}"),
        },
    }
}

/// Renders a human-readable diagnostic report for `deshi doctor` and `/doctor`.
pub fn format_doctor_report(theme: Theme, report: &DoctorReport) -> String {
    let mut out = String::new();
    let badge = |status: CheckStatus| -> String {
        match status {
            CheckStatus::Ok => theme.green("✓"),
            CheckStatus::Warn => theme.yellow("!"),
            CheckStatus::Error => theme.bold_red("✗"),
            CheckStatus::Skipped => theme.dim("·"),
        }
    };

    out.push_str(&format!("{}\n", theme.bold("Deshi Doctor")));
    out.push_str(&format!(
        "  workspace: {}  (trust: {})\n",
        report.cwd, report.trust_source
    ));

    out.push_str(&format!("\n{}\n", theme.bold("Runner & Model")));
    let r = &report.runner;
    if r.reachable {
        out.push_str(&format!(
            "  {} url: {} ({})\n",
            badge(CheckStatus::Ok),
            r.url,
            r.backend
        ));
        let model_status = if r.error.is_some() {
            CheckStatus::Error
        } else {
            CheckStatus::Ok
        };
        let model_err_suffix = r
            .error
            .as_deref()
            .map(|e| format!(" — {e}"))
            .unwrap_or_default();
        out.push_str(&format!(
            "  {} model: {}  (available: {}){}\n",
            badge(model_status),
            r.model.as_deref().unwrap_or("(none)"),
            if r.available_models.is_empty() {
                "none".to_string()
            } else {
                r.available_models.join(", ")
            },
            model_err_suffix
        ));
        out.push_str(&format!(
            "  {} context: window={}  soft_context={}  max_tokens={}\n",
            badge(CheckStatus::Ok),
            r.context_window,
            r.soft_context,
            r.max_tokens
        ));
        let pin_detail = if r.pinned_context_active {
            format!(
                "supported & pinned ({} tok)",
                r.pinned_context_tokens.unwrap_or(0)
            )
        } else if r.pin_context_supported && r.pin_context_enabled {
            "supported & enabled".to_string()
        } else if r.pin_context_supported {
            "supported (disabled by config/flag)".to_string()
        } else {
            "not advertised by server".to_string()
        };
        out.push_str(&format!(
            "  {} capabilities: pin_context={} · loop_guard={} · cancel={} · telemetry={}\n",
            badge(CheckStatus::Ok),
            pin_detail,
            r.loop_guard_supported,
            r.cancel_request_supported,
            r.request_telemetry_supported
        ));
    } else {
        out.push_str(&format!(
            "  {} url: {} — unreachable ({})\n",
            badge(CheckStatus::Error),
            r.url,
            r.error.as_deref().unwrap_or("unknown error")
        ));
        out.push_str(&format!(
            "  {} fallback limits: window={}  soft_context={}  max_tokens={}\n",
            badge(CheckStatus::Skipped),
            r.context_window,
            r.soft_context,
            r.max_tokens
        ));
    }

    out.push_str(&format!("\n{}\n", theme.bold("Config & Context")));
    for fc in &report.config_files {
        out.push_str(&format!(
            "  {} {} — {}\n",
            badge(fc.status),
            fc.path,
            fc.detail
        ));
    }
    if report.context_files.is_empty() {
        out.push_str(&format!(
            "  {} context files: none (run /init to generate AGENTS.md)\n",
            badge(CheckStatus::Skipped)
        ));
    } else {
        out.push_str(&format!(
            "  {} context files: {}\n",
            badge(CheckStatus::Ok),
            report.context_files.join(", ")
        ));
    }
    out.push_str(&format!(
        "  {} memory: {} — {}\n",
        badge(report.memory.status),
        report.memory.path,
        report.memory.detail
    ));

    out.push_str(&format!("\n{}\n", theme.bold("MCP Servers")));
    if report.mcp_configs.is_empty() && report.mcp_servers.is_empty() {
        out.push_str(&format!(
            "  {} no MCP servers configured\n",
            badge(CheckStatus::Skipped)
        ));
    } else {
        for fc in &report.mcp_configs {
            out.push_str(&format!(
                "  {} config {} — {}\n",
                badge(fc.status),
                fc.path,
                fc.detail
            ));
        }
        for s in &report.mcp_servers {
            out.push_str(&format!(
                "  {} server '{}' — {} ({})\n",
                badge(s.status),
                s.name,
                s.detail,
                s.source
            ));
        }
    }

    out.push_str(&format!("\n{}\n", theme.bold("Hooks")));
    if report.hook_files.is_empty() {
        out.push_str(&format!(
            "  {} no hook rules configured\n",
            badge(CheckStatus::Skipped)
        ));
    } else {
        for fc in &report.hook_files {
            out.push_str(&format!(
                "  {} {} — {}\n",
                badge(fc.status),
                fc.path,
                fc.detail
            ));
        }
    }

    out.push_str(&format!("\n{}\n", theme.bold("Skills & Prompts")));
    if report.skill_files.is_empty() && report.prompt_files.is_empty() {
        out.push_str(&format!(
            "  {} no skills or prompt templates found\n",
            badge(CheckStatus::Skipped)
        ));
    } else {
        for fc in &report.skill_files {
            out.push_str(&format!(
                "  {} {} — {}\n",
                badge(fc.status),
                fc.path,
                fc.detail
            ));
        }
        for fc in &report.prompt_files {
            out.push_str(&format!(
                "  {} {} — {}\n",
                badge(fc.status),
                fc.path,
                fc.detail
            ));
        }
    }

    out.push_str(&format!("\n{}\n", theme.bold("Dojo Bus")));
    out.push_str(&format!(
        "  {} {} — {}\n",
        badge(report.dojo.status),
        report.dojo.url,
        report.dojo.detail
    ));

    let errs = report.error_count();
    let warns = report.warning_count();
    let summary = format!("Summary: {errs} error(s), {warns} warning(s)");
    out.push('\n');
    if errs > 0 {
        out.push_str(&format!("{}\n", theme.bold_red(&summary)));
    } else if warns > 0 {
        out.push_str(&format!("{}\n", theme.yellow(&summary)));
    } else {
        out.push_str(&format!("{}\n", theme.green(&summary)));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;
    use tempfile::tempdir;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn doctor_reports_runner_caps_dojo_and_parse_errors() {
        let dir = tempdir().unwrap();
        let dojo_dir = dir.path().join(".dojo");
        fs::create_dir_all(dojo_dir.join("skills")).unwrap();
        // Valid AGENTS.md
        fs::write(dir.path().join("AGENTS.md"), "# Project Rules\n").unwrap();
        // Broken hooks JSON file
        let bad_hooks = dir.path().join("bad-hooks.json");
        fs::write(&bad_hooks, "{ not valid json").unwrap();
        // Valid skill and empty broken skill
        fs::write(
            dojo_dir.join("skills").join("good.md"),
            "---\nname: good\ndescription: Good skill\n---\nUse this.\n",
        )
        .unwrap();
        fs::write(dojo_dir.join("skills").join("empty.md"), "   \n").unwrap();

        // Mock Runner
        let r_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r_addr = r_listener.local_addr().unwrap();
        let r_srv = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = r_listener.accept().await else {
                    break;
                };
                let mut buf = vec![0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                if n == 0 {
                    continue;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                let first = req.lines().next().unwrap_or("");
                let body = if first.starts_with("GET /v1/capabilities") {
                    r#"{"features":{"pin_context":true,"loop_guard":true,"cancel_request":true,"request_telemetry":true}}"#
                } else {
                    r#"{"data":[{"id":"inkling-2","context_window":65536,"max_tokens":4096}]}"#
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sock.write_all(resp.as_bytes()).await;
            }
        });

        // Mock Dojo bus
        let d_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let d_port = d_listener.local_addr().unwrap().port();
        let d_srv = tokio::spawn(async move {
            let Ok((mut sock, _)) = d_listener.accept().await else {
                return;
            };
            let mut buf = vec![0u8; 4096];
            let _ = sock.read(&mut buf).await;
            let body = r#"{"panes":[{"name":"agy"},{"name":"codex"}]}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = sock.write_all(resp.as_bytes()).await;
        });

        let cli = Cli::parse_from([
            "deshi",
            "doctor",
            "--url",
            &format!("http://{r_addr}/v1"),
            "--cwd",
            dir.path().to_str().unwrap(),
            "--approve",
            "--hooks-config",
            bad_hooks.to_str().unwrap(),
            "--no-mcp",
            "--dojo-token",
            "tok123",
            "--dojo-port",
            &d_port.to_string(),
            "--no-color",
        ]);
        let report = run_doctor_cli(&cli).await;
        assert!(report.runner.reachable);
        assert_eq!(report.runner.model.as_deref(), Some("inkling-2"));
        assert_eq!(report.runner.context_window, 65536);
        assert!(report.runner.pin_context_supported);
        assert_eq!(report.dojo.status, CheckStatus::Ok);
        assert!(report.dojo.detail.contains("2 pane(s)"));
        assert!(report
            .hook_files
            .iter()
            .any(|f| f.status == CheckStatus::Error && f.detail.contains("failed to parse")));
        assert!(report
            .skill_files
            .iter()
            .any(|f| f.status == CheckStatus::Ok && f.detail.contains("good")));
        assert!(report
            .skill_files
            .iter()
            .any(|f| f.status == CheckStatus::Error && f.path.ends_with("empty.md")));

        let rendered = format_doctor_report(Theme::new(false), &report);
        assert!(rendered.contains("Deshi Doctor"));
        assert!(rendered.contains("inkling-2"));
        assert!(rendered.contains("65536"));
        assert!(rendered.contains("failed to parse"));

        // Missing requested model on a reachable server must surface as an error while
        // preserving reachable=true.
        let missing_model_cli = Cli::parse_from([
            "deshi",
            "doctor",
            "--url",
            &format!("http://{r_addr}/v1"),
            "--model",
            "nonexistent-model",
            "--cwd",
            dir.path().to_str().unwrap(),
            "--no-mcp",
            "--no-color",
        ]);
        let missing_report = run_doctor_cli(&missing_model_cli).await;
        assert!(missing_report.runner.reachable);
        assert!(
            missing_report
                .runner
                .error
                .as_deref()
                .unwrap_or("")
                .contains("nonexistent-model")
        );
        assert!(missing_report.has_errors());
        let missing_rendered = format_doctor_report(Theme::new(false), &missing_report);
        assert!(missing_rendered.contains("nonexistent-model"));
        assert!(missing_rendered.contains("✗ model:"));

        // Reachable server with an empty model list must also report an error.
        let empty_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let empty_addr = empty_listener.local_addr().unwrap();
        let empty_srv = tokio::spawn(async move {
            for _ in 0..4 {
                let Ok((mut sock, _)) = empty_listener.accept().await else {
                    break;
                };
                let mut buf = vec![0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first = req.lines().next().unwrap_or("");
                let body = if first.starts_with("GET /v1/capabilities") {
                    r#"{"features":{}}"#
                } else {
                    r#"{"data":[]}"#
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sock.write_all(resp.as_bytes()).await;
            }
        });
        let empty_cli = Cli::parse_from([
            "deshi",
            "doctor",
            "--url",
            &format!("http://{empty_addr}/v1"),
            "--cwd",
            dir.path().to_str().unwrap(),
            "--no-mcp",
            "--no-color",
        ]);
        let empty_report = run_doctor_cli(&empty_cli).await;
        assert!(empty_report.runner.reachable);
        assert!(
            empty_report
                .runner
                .error
                .as_deref()
                .unwrap_or("")
                .contains("no available models")
        );
        assert!(empty_report.has_errors());

        empty_srv.abort();
        r_srv.abort();
        d_srv.abort();
    }
}
