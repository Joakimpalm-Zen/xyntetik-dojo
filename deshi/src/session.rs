use crate::spill::{copy_outputs, output_directory, remove_outputs, rewrite_reference};
use crate::goal::{GoalState, GoalStatus};
use crate::plan::ApprovedPlan;
use crate::checkpoints::{
    FileCheckpoint, FileTransitionPlan, plan_tree_transition, plan_undo_last_turn,
};
use crate::runner::{ChatMessage, Origin};
use crate::tasks::TaskItem;
use crate::telemetry::TurnMetrics;
use anyhow::{Context, Result, anyhow};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use uuid::Uuid;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum SessionEntry {
    Header {
        id: String,
        created_at: DateTime<Utc>,
        cwd: String,
        model: String,
        base_url: String,
    },
    Message {
        #[serde(default)]
        id: Option<String>,
        #[serde(default)]
        parent_id: Option<String>,
        timestamp: DateTime<Utc>,
        message: ChatMessage,
    },
    Compaction {
        through: String,
        view: Vec<ChatMessage>,
    },
    Telemetry {
        timestamp: DateTime<Utc>,
        turn: TurnMetrics,
    },
    PermissionReview {
        timestamp: DateTime<Utc>,
        tool_call_id: String,
        tool: String,
        decision: String,
        source: String,
    },
    Leaf {
        #[serde(default)]
        leaf_id: Option<String>,
        timestamp: DateTime<Utc>,
    },
    Name {
        name: String,
        timestamp: DateTime<Utc>,
    },
    ApprovedPlan {
        #[serde(default)]
        plan: Option<ApprovedPlan>,
        timestamp: DateTime<Utc>,
    },
    Checkpoint {
        checkpoint: FileCheckpoint,
    },
    CheckpointUndo {
        checkpoint_ids: Vec<String>,
        timestamp: DateTime<Utc>,
    },
    CheckpointRestore {
        checkpoint_ids: Vec<String>,
        timestamp: DateTime<Utc>,
    },
    Tasks {
        tasks: Vec<TaskItem>,
        timestamp: DateTime<Utc>,
    },
    Goal {
        #[serde(default)]
        goal: Option<GoalState>,
        timestamp: DateTime<Utc>,
    },
}

#[derive(Debug, Clone)]
pub struct SessionNode {
    pub id: String,
    pub parent_id: Option<String>,
    pub timestamp: DateTime<Utc>,
    pub message: ChatMessage,
}

#[derive(Debug, Clone, Serialize)]
pub struct SessionSummaryInfo {
    pub id: String,
    pub name: Option<String>,
    pub model: String,
    pub created_at: Option<DateTime<Utc>>,
    pub messages: usize,
    pub path: PathBuf,
}

/// Pi-inspired DAG tree session store backed by append-only JSONL.
///
/// Every message node records `(id, parent_id)` so `/tree` can inspect or switch to any
/// earlier point in the conversation and branch without losing prior turns. Older linear
/// JSONL files without `id`/`parent_id` are loaded seamlessly as a linear chain.
pub struct SessionStore {
    pub id: String,
    pub name: Option<String>,
    pub path: Option<PathBuf>,
    pub nodes: BTreeMap<String, SessionNode>,
    pub order: Vec<String>,
    pub leaf_id: Option<String>,
    pub approved_plan: Option<ApprovedPlan>,
    pub checkpoints: Vec<FileCheckpoint>,
    pub undone_checkpoints: HashSet<String>,
    pub tasks: Vec<TaskItem>,
    pub goal: Option<GoalState>,
    pub last_write_error: Option<String>,
    compactions: HashMap<String, Vec<ChatMessage>>,
}

fn is_forkable_owner_prompt(msg: &ChatMessage) -> bool {
    if msg.role != "user" {
        return false;
    }
    match msg.origin {
        Some(
            Origin::Retry
            | Origin::Hook
            | Origin::Context
            | Origin::Summary
            | Origin::Retired
            | Origin::Delegated
            | Origin::Unverified,
        ) => false,
        Some(Origin::Request | Origin::Steering | Origin::FollowUp) => true,
        None => {
            let body = msg.content.as_deref().unwrap_or("").trim_start();
            !body.starts_with("<session_summary>\n")
                && !body.starts_with("<session_summary>")
                && !body.starts_with("[Branch summary from previous branch]")
                && !body.starts_with("[Deshi] Generation interrupted (")
                && !body.starts_with("[Deshi] Previous assignment cancelled")
                && !body.starts_with("[from: ")
        }
    }
}

/// Display only. Older requests store the workspace preamble with the prompt.
pub(crate) fn prompt_body(raw: &str) -> &str {
    let text = raw.trim();
    text.strip_prefix("<env>")
        .and_then(|rest| rest.split_once("</env>"))
        .map_or(text, |(_, body)| body.trim())
}

fn owner_prompt_text(msg: &ChatMessage) -> String {
    msg.instruction
        .clone()
        .or_else(|| msg.content.clone())
        .unwrap_or_default()
}

/// Repair only the model view. A missing result says nothing about side effects.
fn repair_history(messages: Vec<ChatMessage>) -> Vec<ChatMessage> {
    let mut out = Vec::with_capacity(messages.len());
    let mut iter = messages.into_iter().filter(|m| {
        m.role != "assistant" || m.tool_calls.as_ref().is_some_and(|calls| !calls.is_empty())
            || !m.content.as_deref().unwrap_or_default().trim().is_empty()
    }).peekable();
    while let Some(message) = iter.next() {
        let calls = message.tool_calls.as_deref().unwrap_or_default();
        let mut results = Vec::new();
        if !calls.is_empty() {
            while iter.peek().is_some_and(|m| m.role == "tool") {
                results.push(iter.next().unwrap());
            }
            out.push(message.clone());
            for call in calls {
                let found = results.iter().position(|m| m.tool_call_id.as_ref() == Some(&call.id));
                out.push(match found {
                    Some(i) => results.remove(i),
                    None => ChatMessage::tool_result_with_status(
                        &call.id,
                        &call.function.name,
                        crate::events::ToolStatus::Interrupted,
                        "Execution interrupted. Outcome unknown. Files may have changed. Check state before retrying.",
                    ),
                });
            }
        } else {
            out.push(message);
        }
    }
    out
}

impl SessionStore {
    pub fn ephemeral() -> Self {
        Self::empty(short_id(), None)
    }

    fn empty(id: String, path: Option<PathBuf>) -> Self {
        Self {
            id,
            name: None,
            path,
            nodes: BTreeMap::new(),
            order: Vec::new(),
            leaf_id: None,
            approved_plan: None,
            goal: None,
            checkpoints: Vec::new(),
            undone_checkpoints: HashSet::new(),
            tasks: Vec::new(),
            last_write_error: None,
            compactions: HashMap::new(),
        }
    }

    pub fn create(cwd: &Path, model: &str, base_url: &str) -> Result<Self> {
        Self::create_in(cwd, None, model, base_url)
    }

    pub fn create_in(
        cwd: &Path,
        session_dir: Option<&Path>,
        model: &str,
        base_url: &str,
    ) -> Result<Self> {
        let id = short_id();
        let dir = resolve_session_dir(cwd, session_dir)?;
        fs::create_dir_all(&dir)?;
        let path = dir.join(format!("{id}.jsonl"));
        Self::create_at(path, id, cwd, model, base_url)
    }

    fn create_at(path: PathBuf, id: String, cwd: &Path, model: &str, base_url: &str) -> Result<Self> {
        let store = Self::empty(id.clone(), Some(path));
        store.append_raw(&SessionEntry::Header {
            id,
            created_at: Utc::now(),
            cwd: cwd.display().to_string(),
            model: model.to_string(),
            base_url: base_url.to_string(),
        })?;
        Ok(store)
    }

    /// Creates a new session with `exact_id`, or loads it if it already exists on disk.
    pub fn load_or_create_exact(
        cwd: &Path,
        exact_id: &str,
        model: &str,
        base_url: &str,
    ) -> Result<(Self, Vec<ChatMessage>, bool)> {
        Self::load_or_create_exact_in(cwd, None, exact_id, model, base_url)
    }

    pub fn load_or_create_exact_in(
        cwd: &Path,
        session_dir: Option<&Path>,
        exact_id: &str,
        model: &str,
        base_url: &str,
    ) -> Result<(Self, Vec<ChatMessage>, bool)> {
        let dir = resolve_session_dir(cwd, session_dir)?;
        fs::create_dir_all(&dir)?;
        let safe_id: String = exact_id
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .collect();
        let id = if safe_id.is_empty() {
            short_id()
        } else {
            safe_id
        };
        let path = dir.join(format!("{id}.jsonl"));
        if path.is_file() {
            let (store, msgs) = Self::load_from_path(path)?;
            return Ok((store, msgs, true));
        }
        if path.exists() {
            return Err(anyhow!(
                "Session path exists but is not a regular file: {}",
                path.display()
            ));
        }
        if session_dir.is_none() {
            let cwd_str = cwd.display().to_string();
            for legacy_dir in legacy_sessions_dirs(cwd)? {
                let legacy_path = legacy_dir.join(format!("{id}.jsonl"));
                if legacy_path.is_file() && session_header_matches_cwd(&legacy_path, &cwd_str) {
                    let (store, msgs) = Self::load_from_path(legacy_path)?;
                    return Ok((store, msgs, true));
                }
            }
        }
        let store = Self::create_at(path, id, cwd, model, base_url)?;
        Ok((store, Vec::new(), false))
    }

    pub fn list_sessions(cwd: &Path) -> Result<Vec<SessionSummaryInfo>> {
        Self::list_sessions_in(cwd, None)
    }

    pub fn list_sessions_in(
        cwd: &Path,
        session_dir: Option<&Path>,
    ) -> Result<Vec<SessionSummaryInfo>> {
        let dir = resolve_session_dir(cwd, session_dir)?;
        if session_dir.is_some() {
            Self::list_sessions_in_dirs(&dir, &[], "")
        } else {
            let legacy = legacy_sessions_dirs(cwd)?;
            Self::list_sessions_in_dirs(&dir, &legacy, &cwd.display().to_string())
        }
    }

    pub fn list_sessions_in_dir(dir: &Path) -> Result<Vec<SessionSummaryInfo>> {
        Self::list_sessions_in_dirs(dir, &[], "")
    }

    /// Lists sessions from `primary_dir` plus any `legacy_dirs` (filtering legacy entries
    /// by matching `Header.cwd` when `expected_cwd` is non-empty so ambiguous legacy slugs
    /// cannot leak sessions across distinct directories).
    pub fn list_sessions_in_dirs(
        primary_dir: &Path,
        legacy_dirs: &[PathBuf],
        expected_cwd: &str,
    ) -> Result<Vec<SessionSummaryInfo>> {
        let mut items = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let all_dirs: Vec<(&Path, bool)> = std::iter::once((primary_dir, false))
            .chain(legacy_dirs.iter().map(|d| (d.as_path(), true)))
            .collect();

        for (dir, is_legacy) in all_dirs {
            if !dir.is_dir() {
                continue;
            }
            for entry in fs::read_dir(dir)? {
                let entry = entry?;
                let path = entry.path();
                if path.extension().and_then(|s| s.to_str()) != Some("jsonl") {
                    continue;
                }
                let Ok(meta) = fs::metadata(&path) else {
                    continue;
                };
                if !meta.is_file() {
                    continue;
                }
                let mtime = meta
                    .modified()
                    .ok()
                    .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
                let mut id = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or("unknown")
                    .to_string();
                let mut name: Option<String> = None;
                let mut model = String::new();
                let mut created_at = None;
                let mut header_cwd: Option<String> = None;
                let mut messages = 0usize;
                if let Ok(file) = fs::File::open(&path) {
                    let mut reader = BufReader::new(file);
                    let mut raw = Vec::new();
                    loop {
                        raw.clear();
                        match reader.read_until(b'\n', &mut raw) {
                            Ok(0) | Err(_) => break,
                            Ok(_) => {
                                let Ok(line) = std::str::from_utf8(&raw) else {
                                    continue;
                                };
                                if let Ok(ent) = serde_json::from_str::<SessionEntry>(line) {
                                    match ent {
                                        SessionEntry::Header {
                                            id: hid,
                                            model: hm,
                                            created_at: hc,
                                            cwd: hcwd,
                                            ..
                                        } => {
                                            id = hid;
                                            model = hm;
                                            created_at = Some(hc);
                                            header_cwd = Some(hcwd);
                                        }
                                        SessionEntry::Message { .. } => messages += 1,
                                        SessionEntry::Name { name: n, .. } => {
                                            let trimmed = n.trim().to_string();
                                            name = if trimmed.is_empty() { None } else { Some(trimmed) };
                                        }
                                        SessionEntry::Telemetry { .. }
                                        | SessionEntry::PermissionReview { .. }
                                        | SessionEntry::Leaf { .. }
                                        | SessionEntry::ApprovedPlan { .. }
                                        | SessionEntry::Checkpoint { .. }
                                        | SessionEntry::CheckpointUndo { .. }
                                        | SessionEntry::CheckpointRestore { .. }
                                        | SessionEntry::Tasks { .. }
                                        | SessionEntry::Compaction { .. } | SessionEntry::Goal { .. } => {}
                                    }
                                }
                            }
                        }
                    }
                }
                if is_legacy
                    && !expected_cwd.is_empty()
                    && header_cwd.as_deref() != Some(expected_cwd)
                {
                    continue;
                }
                if !seen.insert(id.clone()) {
                    continue;
                }
                items.push((
                    mtime,
                    SessionSummaryInfo {
                        id,
                        name,
                        model,
                        created_at,
                        messages,
                        path,
                    },
                ));
            }
        }
        items.sort_by(|a, b| b.0.cmp(&a.0));
        Ok(items.into_iter().map(|(_, s)| s).collect())
    }

    pub fn load_latest(cwd: &Path) -> Result<(Self, Vec<ChatMessage>)> {
        Self::load_latest_in(cwd, None)
    }

    pub fn load_latest_in(
        cwd: &Path,
        session_dir: Option<&Path>,
    ) -> Result<(Self, Vec<ChatMessage>)> {
        let sessions = Self::list_sessions_in(cwd, session_dir)?;
        let latest = sessions
            .into_iter()
            .next()
            .ok_or_else(|| anyhow!("No saved sessions found for {}", cwd.display()))?;
        Self::load_from_path(latest.path)
    }

    pub fn load_by_prefix(cwd: &Path, prefix: &str) -> Result<(Self, Vec<ChatMessage>)> {
        Self::load_by_prefix_in(cwd, None, prefix)
    }

    pub fn load_by_prefix_in(
        cwd: &Path,
        session_dir: Option<&Path>,
        prefix: &str,
    ) -> Result<(Self, Vec<ChatMessage>)> {
        let sessions = Self::list_sessions_in(cwd, session_dir)?;
        let id_matches: Vec<_> = sessions
            .iter()
            .filter(|s| s.id.starts_with(prefix))
            .collect();
        if id_matches.len() == 1 {
            return Self::load_from_path(id_matches[0].path.clone());
        }
        if id_matches.len() > 1 {
            return Err(anyhow!(
                "Prefix '{prefix}' matched {} sessions; please provide more characters",
                id_matches.len()
            ));
        }
        let needle = prefix.trim().to_ascii_lowercase();
        let name_matches: Vec<_> = sessions
            .iter()
            .filter(|s| {
                s.name
                    .as_deref()
                    .map(|n| n.to_ascii_lowercase() == needle)
                    .unwrap_or(false)
            })
            .collect();
        match name_matches.len() {
            0 => Err(anyhow!("No session matching '{prefix}'")),
            1 => Self::load_from_path(name_matches[0].path.clone()),
            n => Err(anyhow!(
                "Name '{prefix}' matched {n} sessions; specify the session ID prefix instead"
            )),
        }
    }

    /// Opens a session by file path (when `spec` points to an existing regular file) or
    /// by full/partial ID or display name within `session_dir` / `cwd`.
    pub fn load_by_path_or_id_in(
        cwd: &Path,
        session_dir: Option<&Path>,
        spec: &str,
    ) -> Result<(Self, Vec<ChatMessage>)> {
        let candidate = PathBuf::from(spec);
        let resolved = if candidate.is_absolute() {
            candidate
        } else {
            cwd.join(&candidate)
        };
        if resolved.is_file() {
            return Self::load_from_path(resolved);
        }
        if Path::new(spec).is_file() {
            return Self::load_from_path(PathBuf::from(spec));
        }
        Self::load_by_prefix_in(cwd, session_dir, spec)
    }

    /// Persists a display name on disk (write-before-mutate) and updates `self.name`.
    pub fn try_set_name(&mut self, name: &str) -> Result<()> {
        let trimmed = name.trim().to_string();
        self.append_raw(&SessionEntry::Name {
            name: trimmed.clone(),
            timestamp: Utc::now(),
        })?;
        self.name = if trimmed.is_empty() {
            None
        } else {
            Some(trimmed)
        };
        Ok(())
    }

    /// Renames a saved session file on disk by appending a `Name` entry.
    pub(crate) fn delete_session_file(path: &Path) -> Result<()> {
        fs::remove_file(path)?;
        remove_outputs(&output_directory(path))
            .context("Session deleted, but could not clean up spilled output")
    }

    pub fn rename_session_file(path: &Path, new_name: &str) -> Result<()> {
        let (mut store, _) = Self::load_from_path(path.to_path_buf())?;
        store.try_set_name(new_name)
    }

    /// Validates and loads an external JSONL session file strictly in memory (`path = None`)
    /// without copying to disk (used by `/import` under `--no-session`).
    pub fn load_ephemeral_import(source: &Path) -> Result<(Self, Vec<ChatMessage>)> {
        let (mut parsed, msgs) = Self::load_from_path(source.to_path_buf())?;
        let raw_text = fs::read_to_string(source)
            .with_context(|| format!("Failed reading session file {}", source.display()))?;
        let has_valid_entry = raw_text.lines().any(|line| {
            matches!(
                serde_json::from_str::<SessionEntry>(line),
                Ok(SessionEntry::Header { .. } | SessionEntry::Message { .. })
            )
        });
        if !has_valid_entry {
            return Err(anyhow!(
                "File {} does not contain valid Deshi session JSONL entries",
                source.display()
            ));
        }
        parsed.path = None;
        Ok((parsed, msgs))
    }

    /// Imports an external JSONL session file into the target session directory, preserving
    /// its ID, and loads it. Refuses to overwrite an existing session with the same ID.
    pub fn import_from_path_in(
        source: &Path,
        cwd: &Path,
        session_dir: Option<&Path>,
    ) -> Result<(Self, Vec<ChatMessage>)> {
        let (parsed, _) = Self::load_from_path(source.to_path_buf())?;
        let raw_text = fs::read_to_string(source)
            .with_context(|| format!("Failed reading session file {}", source.display()))?;
        let has_valid_entry = raw_text.lines().any(|line| {
            matches!(
                serde_json::from_str::<SessionEntry>(line),
                Ok(SessionEntry::Header { .. } | SessionEntry::Message { .. })
            )
        });
        if !has_valid_entry {
            return Err(anyhow!(
                "File {} does not contain valid Deshi session JSONL entries",
                source.display()
            ));
        }
        let dir = resolve_session_dir(cwd, session_dir)?;
        fs::create_dir_all(&dir)?;
        let safe_id: String = parsed
            .id
            .chars()
            .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
            .collect();
        let id = if safe_id.is_empty() {
            short_id()
        } else {
            safe_id
        };
        let dest = dir.join(format!("{id}.jsonl"));
        if dest.canonicalize().ok() == source.canonicalize().ok() {
            return Self::load_from_path(dest);
        }
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&dest)
            .with_context(|| {
                format!(
                    "Cannot import session '{id}': destination {} already exists or cannot be written",
                    dest.display()
                )
            })?;
        let source_outputs = output_directory(source);
        let target_outputs = output_directory(&dest);
        let copied = match copy_outputs(&source_outputs, &target_outputs) {
            Ok(copied) => copied,
            Err(error) => {
                drop(f);
                let _ = fs::remove_file(&dest);
                return Err(error);
            }
        };
        let write = (|| -> Result<()> {
            if copied {
                let relative = Path::new(source_outputs.file_name().unwrap_or_default());
                for line in raw_text.lines() {
                    let parsed = serde_json::from_str::<SessionEntry>(line);
                    match parsed {
                        Ok(mut entry @ SessionEntry::Message { .. }) => {
                            if let SessionEntry::Message { message, .. } = &mut entry {
                                rewrite_reference(message, &source_outputs, &target_outputs);
                                rewrite_reference(message, relative, &target_outputs);
                            }
                            serde_json::to_writer(&mut f, &entry)?;
                        }
                        Ok(mut entry @ SessionEntry::Compaction { .. }) => {
                            if let SessionEntry::Compaction { view, .. } = &mut entry {
                                for message in view {
                                    rewrite_reference(message, &source_outputs, &target_outputs);
                                    rewrite_reference(message, relative, &target_outputs);
                                }
                            }
                            serde_json::to_writer(&mut f, &entry)?;
                        }
                        _ => {
                            f.write_all(line.as_bytes())?;
                        }
                    }
                    f.write_all(b"\n")?;
                }
            } else {
                f.write_all(raw_text.as_bytes())?;
            }
            f.flush()?;
            Ok(())
        })();
        if let Err(error) = write {
            drop(f);
            let _ = fs::remove_file(&dest);
            if copied {
                let _ = remove_outputs(&target_outputs);
            }
            return Err(error);
        }
        Self::load_from_path(dest)
    }

    pub fn load_from_path(path: PathBuf) -> Result<(Self, Vec<ChatMessage>)> {
        Self::load_observing(path, |_| {})
    }

    /// Let an offline reader collect metadata in the same pass that rebuilds
    /// the active branch. The usual resume path needs no extra state.
    pub(crate) fn load_observing(
        path: PathBuf,
        mut observe: impl FnMut(&SessionEntry),
    ) -> Result<(Self, Vec<ChatMessage>)> {
        if !path.is_file() {
            return Err(anyhow!(
                "Session path is not a regular file: {}",
                path.display()
            ));
        }
        let file = fs::File::open(&path)
            .with_context(|| format!("Failed to open session {}", path.display()))?;
        let mut reader = BufReader::new(file);
        let mut id = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("resumed")
            .to_string();
        let mut name: Option<String> = None;
        let mut nodes = BTreeMap::new();
        let mut order = Vec::new();
        let mut last_msg_id: Option<String> = None;
        let mut active_leaf: Option<String> = None;
        let mut compactions = HashMap::new();
        let mut approved_plan: Option<ApprovedPlan> = None;
        let mut goal: Option<GoalState> = None;
        let mut checkpoints = Vec::new();
        let mut undone_checkpoints = HashSet::new();
        let mut tasks: Vec<TaskItem> = Vec::new();
        let mut seq = 0usize;
        let mut raw = Vec::new();

        loop {
            raw.clear();
            match reader.read_until(b'\n', &mut raw) {
                Ok(0) => break,
                Err(e) => {
                    return Err(e)
                        .with_context(|| format!("Failed reading session {}", path.display()));
                }
                Ok(_) => {
                    let Ok(line) = std::str::from_utf8(&raw) else {
                        continue;
                    };
                    if line.trim().is_empty() {
                        continue;
                    }
                    if let Ok(entry) = serde_json::from_str::<SessionEntry>(line) {
                        observe(&entry);
                        match entry {
                            SessionEntry::Header { id: hid, .. } => id = hid,
                            SessionEntry::Compaction { through, view } => {
                                if nodes.contains_key(&through) {
                                    compactions.insert(through, view);
                                }
                            }
                            SessionEntry::Message {
                                id: nid,
                                parent_id,
                                timestamp,
                                message,
                            } => {
                                seq += 1;
                                let node_id = nid.unwrap_or_else(|| format!("n{seq:04}"));
                                let parent = parent_id.or_else(|| last_msg_id.clone());
                                nodes.insert(
                                    node_id.clone(),
                                    SessionNode {
                                        id: node_id.clone(),
                                        parent_id: parent,
                                        timestamp,
                                        message,
                                    },
                                );
                                order.push(node_id.clone());
                                last_msg_id = Some(node_id.clone());
                                active_leaf = Some(node_id);
                            }
                            SessionEntry::Leaf { leaf_id, .. } => match leaf_id {
                                Some(target) if nodes.contains_key(&target) => {
                                    active_leaf = Some(target);
                                }
                                None => {
                                    active_leaf = None;
                                }
                                Some(_) => {}
                            },
                            SessionEntry::Name { name: n, .. } => {
                                let trimmed = n.trim().to_string();
                                name = if trimmed.is_empty() { None } else { Some(trimmed) };
                            }
                            SessionEntry::ApprovedPlan { plan, .. } => {
                                approved_plan = plan;
                            }
                            SessionEntry::Checkpoint { checkpoint } => {
                                checkpoints.push(checkpoint);
                            }
                            SessionEntry::CheckpointUndo { checkpoint_ids, .. } => {
                                for cid in checkpoint_ids {
                                    undone_checkpoints.insert(cid);
                                }
                            }
                            SessionEntry::CheckpointRestore { checkpoint_ids, .. } => {
                                for cid in checkpoint_ids {
                                    undone_checkpoints.remove(&cid);
                                }
                            }
                            SessionEntry::Tasks { tasks: t, .. } => {
                                tasks = t;
                            }
                            SessionEntry::Goal { goal: g, .. } => {
                                // Never auto-execute a previously running goal on session reload;
                                // restore as Paused and require confirmation before running a
                                // persisted/imported shell command verifier.
                                goal = g.map(|mut state| {
                                    if state.status == GoalStatus::Running {
                                        state.status = GoalStatus::Paused;
                                    }
                                    if matches!(
                                        state.verifier,
                                        crate::goal::GoalVerifier::Command { .. }
                                    ) {
                                        state.needs_confirm_on_resume = true;
                                    }
                                    state
                                });
                            }
                            SessionEntry::Telemetry { .. } | SessionEntry::PermissionReview { .. } => {}
                        }
                    }
                }
            }
        }

        let store = Self {
            id,
            name,
            path: Some(path),
            nodes,
            order,
            leaf_id: active_leaf,
            approved_plan,
            checkpoints,
            undone_checkpoints,
            tasks,
            goal,
            last_write_error: None,
            compactions,
        };
        let active_msgs = store.active_messages();
        Ok((store, active_msgs))
    }

    /// Persists the current task checklist to the session JSONL (write-before-mutate).
    pub fn try_set_tasks(&mut self, tasks: &[TaskItem]) -> Result<()> {
        let next = tasks.to_vec();
        self.append_raw(&SessionEntry::Tasks {
            tasks: next.clone(),
            timestamp: Utc::now(),
        })?;
        self.tasks = next;
        Ok(())
    }

    pub fn set_tasks(&mut self, tasks: &[TaskItem]) {
        if let Err(e) = self.try_set_tasks(tasks) {
            self.record_write_error(&e);
        }
    }

    /// Clones the entire active branch into a brand-new ephemeral (in-memory) session,
    /// preserving original branch DAG nodes, message origins, and branch compaction snapshots.
    pub fn clone_ephemeral(&self) -> (Self, Vec<ChatMessage>) {
        let mut cloned = Self::ephemeral();
        for old_id in self.active_branch_ids() {
            let new_id = cloned.append_message(&self.nodes[&old_id].message);
            if let Some(view) = self.compactions.get(&old_id) {
                cloned.compactions.insert(new_id, view.clone());
            }
        }
        let active = cloned.active_messages();
        (cloned, active)
    }

    /// Clones the entire active branch into a brand-new session file on disk (Pi's `/clone`),
    /// preserving original branch DAG nodes, message origins, and branch compaction snapshots.
    pub fn clone_to_new_in(
        &self,
        cwd: &Path,
        session_dir: Option<&Path>,
        model: &str,
        base_url: &str,
    ) -> Result<(Self, Vec<ChatMessage>)> {
        let mut cloned = Self::create_in(cwd, session_dir, model, base_url)?;
        let branch_ids = self.active_branch_ids();
        let mut messages: Vec<_> = branch_ids.iter().map(|id| self.nodes[id].message.clone()).collect();
        self.copy_history_with_outputs(&mut cloned, &mut messages, &branch_ids)?;
        let active = cloned.active_messages();
        Ok((cloned, active))
    }

    /// Duplicates the active branch into a brand-new session file on disk (used by `--fork`).
    pub fn fork_to_new(&self, cwd: &Path, model: &str, base_url: &str) -> Result<(Self, Vec<ChatMessage>)> {
        self.clone_to_new_in(cwd, None, model, base_url)
    }

    /// Lists `(node_id, text)` for owner prompts along the active branch in chronological order,
    /// excluding synthetic recovery notices, compaction checkpoints, hook injections, and branch notes.
    pub fn active_user_nodes(&self) -> Vec<(String, String)> {
        let mut chain = Vec::new();
        let mut cur = self.leaf_id.clone();
        let mut guard = 0usize;
        while let Some(id) = cur {
            guard += 1;
            if guard > self.nodes.len() + 1 {
                break;
            }
            let Some(node) = self.nodes.get(&id) else {
                break;
            };
            if is_forkable_owner_prompt(&node.message) {
                chain.push((node.id.clone(), owner_prompt_text(&node.message)));
            }
            cur = node.parent_id.clone();
        }
        chain.reverse();
        chain
    }

    pub(crate) fn resolve_user_node(&self, selector: &str) -> Result<String> {
        let users = self.active_user_nodes();
        if users.is_empty() {
            return Err(anyhow!("No earlier user messages to fork from"));
        }
        let trimmed = selector.trim();
        if trimmed.is_empty() {
            return Err(anyhow!("Supply a user message number or node ID"));
        }
        if let Some((id, _)) = users.iter().find(|(id, _)| id == trimmed) {
            return Ok(id.clone());
        }
        let ordinal = if trimmed.starts_with('0') {
            None
        } else {
            trimmed.parse::<usize>().ok()
        };
        if let Some(user) = ordinal.and_then(|num| num.checked_sub(1)).and_then(|index| users.get(index)) {
            return Ok(user.0.clone());
        }
        let matches: Vec<_> = users
            .iter()
            .filter(|(id, _)| id.starts_with(trimmed))
            .collect();
        match matches.as_slice() {
            [(id, _)] => Ok(id.clone()),
            [] if ordinal.is_some() => Err(anyhow!(
                "User message index {trimmed} out of range (1..={})",
                users.len()
            )),
            [] => Err(anyhow!("No user message matching '{trimmed}'")),
            _ => Err(anyhow!(
                "Prefix '{trimmed}' matched {} user messages; provide more characters",
                matches.len()
            )),
        }
    }

    fn resolve_fork_prefix(&self, selector: &str) -> Result<(Vec<ChatMessage>, String)> {
        let chosen_id = self.resolve_user_node(selector)?;
        let chosen_node = self
            .nodes
            .get(&chosen_id)
            .ok_or_else(|| anyhow!("Node '{chosen_id}' not found"))?;
        let prompt_text = owner_prompt_text(&chosen_node.message);

        // Collect all ancestor messages strictly before chosen_node.
        let mut prior = Vec::new();
        let mut cur = chosen_node.parent_id.clone();
        let mut guard = 0usize;
        while let Some(id) = cur {
            guard += 1;
            if guard > self.nodes.len() + 1 {
                break;
            }
            let Some(node) = self.nodes.get(&id) else {
                break;
            };
            prior.push(node.message.clone());
            cur = node.parent_id.clone();
        }
        prior.reverse();
        Ok((prior, prompt_text))
    }

    /// Creates a brand-new ephemeral session forked from an earlier user message (used under `--no-session`).
    pub fn fork_ephemeral_from_user_node(
        &self,
        selector: &str,
    ) -> Result<(Self, Vec<ChatMessage>, String)> {
        let (prior, prompt_text) = self.resolve_fork_prefix(selector)?;
        let mut forked = Self::ephemeral();
        for msg in &prior {
            forked.append_message(msg);
        }
        Ok((forked, prior, prompt_text))
    }

    /// Creates a brand-new session forked from an earlier user message on the active branch
    /// (Pi's `/fork`): copies history strictly *before* the chosen user message and returns
    /// `(new_store, copied_messages, selected_user_prompt)` so the user can edit & re-submit it.
    pub fn fork_from_user_node_in(
        &self,
        selector: &str,
        cwd: &Path,
        session_dir: Option<&Path>,
        model: &str,
        base_url: &str,
    ) -> Result<(Self, Vec<ChatMessage>, String)> {
        let (mut prior, prompt_text) = self.resolve_fork_prefix(selector)?;
        let mut forked = Self::create_in(cwd, session_dir, model, base_url)?;
        // A fork copies the original prefix, without the later compacted views.
        self.copy_history_with_outputs(&mut forked, &mut prior, &[])?;
        Ok((forked, prior, prompt_text))
    }

    /// Rebase stored output paths on the copy. A clone also carries each checkpoint
    /// through the matching new node, without copying all snapshots into a second map.
    fn copy_history_with_outputs(
        &self,
        destination: &mut Self,
        messages: &mut [ChatMessage],
        snapshot_sources: &[String],
    ) -> Result<()> {
        let path = destination.path.clone().expect("persistent derived session");
        let target = output_directory(&path);
        let mut copied = false;
        let result = (|| -> Result<()> {
            let source = self.path.as_deref().map(output_directory);
            if let Some(source) = &source {
                copied = copy_outputs(source, &target)?;
            }
            let rewrite = |message: &mut ChatMessage| {
                if copied && let Some(source) = &source {
                    rewrite_reference(message, source, &target);
                }
            };
            for (idx, message) in messages.iter_mut().enumerate() {
                rewrite(message);
                destination.try_append_message(message)?;
                if let Some(snapshot) = snapshot_sources.get(idx).and_then(|id| self.compactions.get(id)) {
                    let mut view = snapshot.clone();
                    view.iter_mut().for_each(rewrite);
                    destination.save_compaction(&view)?;
                }
            }
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&path);
            if copied {
                let _ = remove_outputs(&target);
            }
        }
        result
    }

    pub fn transcript(&self) -> Vec<ChatMessage> {
        self.active_branch_ids().iter().map(|id| self.nodes[id].message.clone()).collect()
    }

    /// The leaf identifies the entire prefix on this branch. No DAG node is
    /// changed, so checkout before that leaf sees the original transcript.
    pub fn save_compaction(&mut self, view: &[ChatMessage]) -> Result<()> {
        let Some(through) = self.leaf_id.clone() else { return Ok(()) };
        self.append_raw(&SessionEntry::Compaction { through: through.clone(), view: view.to_vec() })?;
        self.compactions.insert(through, view.to_vec());
        Ok(())
    }

    pub fn active_messages(&self) -> Vec<ChatMessage> {
        let branch = self.active_branch_ids();
        let mut view = Vec::new();
        let mut start = 0;
        for (i, id) in branch.iter().enumerate().rev() {
            if let Some(snapshot) = self.compactions.get(id) {
                view = snapshot.clone();
                start = i + 1;
                break;
            }
        }
        view.extend(branch[start..].iter().map(|id| self.nodes[id].message.clone()));
        repair_history(view)
    }

    /// Resolves a unique node ID prefix in this session tree.
    pub fn resolve_node_prefix(&self, id_prefix: &str) -> Result<String> {
        let matches: Vec<String> = self
            .order
            .iter()
            .filter(|id| id.starts_with(id_prefix))
            .cloned()
            .collect();
        match matches.len() {
            0 => Err(anyhow!("No tree node matching '{id_prefix}'")),
            1 => Ok(matches[0].clone()),
            n => Err(anyhow!(
                "Prefix '{id_prefix}' matched {n} nodes; provide more characters"
            )),
        }
    }

    /// Returns node IDs from root to `leaf` (inclusive).
    pub fn branch_node_ids(&self, leaf: Option<&str>) -> Vec<String> {
        let mut chain = Vec::new();
        let mut cur = leaf.map(str::to_string);
        let mut guard = 0usize;
        while let Some(id) = cur {
            guard += 1;
            if guard > self.nodes.len() + 1 {
                break;
            }
            let Some(node) = self.nodes.get(&id) else {
                break;
            };
            chain.push(node.id.clone());
            cur = node.parent_id.clone();
        }
        chain.reverse();
        chain
    }

    /// Returns node IDs along the active branch from root to `leaf_id`.
    pub fn active_branch_ids(&self) -> Vec<String> {
        self.branch_node_ids(self.leaf_id.as_deref())
    }

    /// Returns the active assignment node, skipping continuations and synthetic input.
    pub fn active_turn_user_node_id(&self) -> Option<String> {
        let mut cur = self.leaf_id.clone();
        let mut guard = 0usize;
        while let Some(id) = cur {
            guard += 1;
            if guard > self.nodes.len() + 1 {
                break;
            }
            let Some(node) = self.nodes.get(&id) else {
                break;
            };
            match node.message.origin {
                Some(Origin::Request | Origin::Delegated) => return Some(node.id.clone()),
                Some(Origin::Retired) => return None,
                _ => {}
            }
            cur = node.parent_id.clone();
        }
        None
    }

    /// Records a file checkpoint (writing to disk before mutating memory).
    pub fn try_append_checkpoint(&mut self, checkpoint: FileCheckpoint) -> Result<()> {
        self.append_raw(&SessionEntry::Checkpoint {
            checkpoint: checkpoint.clone(),
        })?;
        self.checkpoints.push(checkpoint);
        Ok(())
    }

    pub fn append_checkpoint(&mut self, checkpoint: FileCheckpoint) {
        if let Err(e) = self.try_append_checkpoint(checkpoint) {
            self.record_write_error(&e);
        }
    }

    /// Marks checkpoint IDs as undone via `/undo` and persists the marker.
    pub fn record_checkpoint_undo(&mut self, checkpoint_ids: &[String]) {
        if checkpoint_ids.is_empty() {
            return;
        }
        if let Err(e) = self.append_raw(&SessionEntry::CheckpointUndo {
            checkpoint_ids: checkpoint_ids.to_vec(),
            timestamp: Utc::now(),
        }) {
            self.record_write_error(&e);
            return;
        }
        for id in checkpoint_ids {
            self.undone_checkpoints.insert(id.clone());
        }
    }

    /// Marks replayed checkpoint IDs as active on disk again and persists the marker.
    pub fn record_checkpoint_restore(&mut self, checkpoint_ids: &[String]) {
        let to_clear: Vec<String> = checkpoint_ids
            .iter()
            .filter(|id| self.undone_checkpoints.contains(*id))
            .cloned()
            .collect();
        if to_clear.is_empty() {
            return;
        }
        if let Err(e) = self.append_raw(&SessionEntry::CheckpointRestore {
            checkpoint_ids: to_clear.clone(),
            timestamp: Utc::now(),
        }) {
            self.record_write_error(&e);
            return;
        }
        for id in to_clear {
            self.undone_checkpoints.remove(&id);
        }
    }

    /// Plans an `/undo` of the last file-modifying turn on the active branch.
    pub fn plan_undo(&self) -> FileTransitionPlan {
        let active = self.active_branch_ids();
        plan_undo_last_turn(&active, &self.checkpoints, &self.undone_checkpoints)
    }

    /// Plans file restoration when switching from `from_leaf` to `to_leaf`.
    pub fn plan_tree_file_transition(
        &self,
        from_leaf: Option<&str>,
        to_leaf: Option<&str>,
    ) -> FileTransitionPlan {
        let from_branch = self.branch_node_ids(from_leaf);
        let to_branch = self.branch_node_ids(to_leaf);
        plan_tree_transition(
            &from_branch,
            &to_branch,
            &self.checkpoints,
            &self.undone_checkpoints,
        )
    }

    /// Switches the active branch leaf to any node matching `id_prefix` and persists a leaf marker.
    pub fn checkout(&mut self, id_prefix: &str) -> Result<Vec<ChatMessage>> {
        let target = Some(self.resolve_node_prefix(id_prefix)?);
        self.append_raw(&SessionEntry::Leaf {
            leaf_id: target.clone(),
            timestamp: Utc::now(),
        })?;
        self.leaf_id = target;
        Ok(self.active_messages())
    }

    /// Collects non-system messages strictly along the branch being abandoned when switching
    /// from the current leaf to `target_id_prefix`, starting right after their deepest common
    /// ancestor and ending at the current leaf (in chronological order).
    /// Returns an empty list if the current leaf is already an ancestor of (or equal to) target.
    pub fn abandoned_branch_messages(&self, target_id_prefix: &str) -> Result<Vec<ChatMessage>> {
        let matches: Vec<String> = self
            .order
            .iter()
            .filter(|id| id.starts_with(target_id_prefix))
            .cloned()
            .collect();
        let target_id = match matches.len() {
            0 => return Err(anyhow!("No tree node matching '{target_id_prefix}'")),
            1 => matches[0].clone(),
            n => {
                return Err(anyhow!(
                    "Prefix '{target_id_prefix}' matched {n} nodes; provide more characters"
                ));
            }
        };

        let mut target_ancestors: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        let mut cursor = Some(target_id);
        let mut guard = 0usize;
        while let Some(id) = cursor {
            if !target_ancestors.insert(id.clone()) || guard > self.nodes.len() + 1 {
                break;
            }
            guard += 1;
            cursor = self.nodes.get(&id).and_then(|n| n.parent_id.clone());
        }

        let mut abandoned = Vec::new();
        let mut cur = self.leaf_id.clone();
        let mut steps = 0usize;
        while let Some(id) = cur {
            if target_ancestors.contains(&id) || steps > self.nodes.len() + 1 {
                break;
            }
            steps += 1;
            if let Some(node) = self.nodes.get(&id) {
                if node.message.role != "system" {
                    abandoned.push(node.message.clone());
                }
                cur = node.parent_id.clone();
            } else {
                break;
            }
        }
        abandoned.reverse();
        Ok(abandoned)
    }

    /// Persists or clears the active verified goal for this session (write-before-mutate).
    pub fn try_set_goal(&mut self, goal: Option<GoalState>) -> Result<()> {
        self.append_raw(&SessionEntry::Goal {
            goal: goal.clone(),
            timestamp: Utc::now(),
        })?;
        self.goal = goal;
        Ok(())
    }

    pub fn set_goal(&mut self, goal: Option<GoalState>) {
        if let Err(e) = self.try_set_goal(goal) {
            self.record_write_error(&e);
        }
    }

    /// Persists or clears the approved plan for this session (write-before-mutate).
    pub fn try_set_approved_plan(&mut self, plan: Option<ApprovedPlan>) -> Result<()> {
        self.append_raw(&SessionEntry::ApprovedPlan {
            plan: plan.clone(),
            timestamp: Utc::now(),
        })?;
        self.approved_plan = plan;
        Ok(())
    }

    pub fn set_approved_plan(&mut self, plan: Option<ApprovedPlan>) {
        if let Err(e) = self.try_set_approved_plan(plan) {
            self.record_write_error(&e);
        }
    }

    /// Resets the active leaf back to the root system prompt node (used by `/clear`),
    /// persisting a leaf marker before updating in-memory state so disk and memory stay consistent.
    pub fn try_reset_to_root(&mut self) -> Result<()> {
        let root = self.order.first().cloned();
        self.append_raw(&SessionEntry::Leaf {
            leaf_id: root.clone(),
            timestamp: Utc::now(),
        })?;
        self.leaf_id = root;
        Ok(())
    }

    /// Resets the active leaf back to the root system prompt node (used by `/clear`).
    pub fn reset_to_root(&mut self) {
        if let Err(e) = self.try_reset_to_root() {
            self.record_write_error(&e);
        }
    }

    /// Renders an ASCII tree of all branches in this session.
    pub fn render_tree(&self) -> String {
        if self.order.is_empty() {
            return "(empty session)".to_string();
        }
        let mut children: HashMap<Option<String>, Vec<String>> = HashMap::new();
        for id in &self.order {
            if let Some(node) = self.nodes.get(id) {
                children
                    .entry(node.parent_id.clone())
                    .or_default()
                    .push(id.clone());
            }
        }
        let mut out = String::new();
        if let Some(roots) = children.get(&None) {
            for root in roots {
                self.render_node(root, "", true, &children, &mut out);
            }
        }
        out
    }

    fn render_node(
        &self,
        id: &str,
        prefix: &str,
        is_last: bool,
        children: &HashMap<Option<String>, Vec<String>>,
        out: &mut String,
    ) {
        let Some(node) = self.nodes.get(id) else {
            return;
        };
        let marker = if self.leaf_id.as_deref() == Some(id) {
            "*"
        } else {
            " "
        };
        let branch = if prefix.is_empty() {
            ""
        } else if is_last {
            "└─ "
        } else {
            "├─ "
        };
        let content = node.message.content.as_deref().unwrap_or("");
        let shown = if node.message.role == "user" {
            node.message.instruction.as_deref().unwrap_or_else(|| prompt_body(content))
        } else {
            content
        };
        let preview = shown
            .lines()
            .find(|l| !l.trim().is_empty())
            .unwrap_or(if node.message.tool_calls.is_some() {
                "[tool_calls]"
            } else {
                ""
            });
        let clipped: String = preview.chars().take(60).collect();
        let node_cps: Vec<&FileCheckpoint> = self
            .checkpoints
            .iter()
            .filter(|cp| cp.node_id == id)
            .collect();
        let cp_tag = if node_cps.is_empty() {
            String::new()
        } else {
            let undone_all = node_cps
                .iter()
                .all(|cp| self.undone_checkpoints.contains(&cp.id));
            let noun = if node_cps.len() == 1 { "file" } else { "files" };
            if undone_all {
                format!(" [{} {noun}, undone]", node_cps.len())
            } else {
                format!(" [{} {noun}]", node_cps.len())
            }
        };
        out.push_str(&format!(
            "{marker} {prefix}{branch}[{}] {}: {clipped}{cp_tag}\n",
            &id[..id.len().min(8)],
            node.message.role
        ));

        let next_prefix = if prefix.is_empty() {
            "  ".to_string()
        } else if is_last {
            format!("{prefix}   ")
        } else {
            format!("{prefix}│  ")
        };

        if let Some(kids) = children.get(&Some(id.to_string())) {
            let count = kids.len();
            for (i, kid) in kids.iter().enumerate() {
                self.render_node(kid, &next_prefix, i + 1 == count, children, out);
            }
        }
    }

    fn append_raw(&self, entry: &SessionEntry) -> Result<()> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        let mut file = OpenOptions::new().create(true).append(true).open(path)?;
        let line = serde_json::to_string(entry)?;
        writeln!(file, "{line}")?;
        Ok(())
    }

    fn record_write_error(&mut self, err: &anyhow::Error) {
        let msg = err.to_string();
        eprintln!("warn: failed to persist session {}: {msg}", self.id);
        self.last_write_error = Some(msg);
    }

    pub fn try_append_message(&mut self, message: &ChatMessage) -> Result<String> {
        let node_id = short_node_id();
        let parent_id = self.leaf_id.clone();
        let now = Utc::now();
        self.append_raw(&SessionEntry::Message {
            id: Some(node_id.clone()),
            parent_id: parent_id.clone(),
            timestamp: now,
            message: message.clone(),
        })?;
        self.nodes.insert(
            node_id.clone(),
            SessionNode {
                id: node_id.clone(),
                parent_id,
                timestamp: now,
                message: message.clone(),
            },
        );
        self.order.push(node_id.clone());
        self.leaf_id = Some(node_id.clone());
        Ok(node_id)
    }

    pub fn append_message(&mut self, message: &ChatMessage) -> String {
        match self.try_append_message(message) {
            Ok(id) => id,
            Err(e) => {
                self.record_write_error(&e);
                self.leaf_id.clone().unwrap_or_default()
            }
        }
    }

    pub fn try_append_telemetry(&mut self, turn: &TurnMetrics) -> Result<()> {
        self.append_raw(&SessionEntry::Telemetry {
            timestamp: Utc::now(),
            turn: turn.clone(),
        })
    }

    pub(crate) fn append_permission_review(
        &mut self,
        tool_call_id: &str,
        tool: &str,
        decision: &str,
        source: &str,
    ) {
        let entry = SessionEntry::PermissionReview {
            timestamp: Utc::now(),
            tool_call_id: tool_call_id.into(),
            tool: tool.into(),
            decision: decision.into(),
            source: source.into(),
        };
        if let Err(error) = self.append_raw(&entry) {
            self.record_write_error(&error);
        }
    }

    pub fn append_telemetry(&mut self, turn: &TurnMetrics) {
        if let Err(e) = self.try_append_telemetry(turn) {
            self.record_write_error(&e);
        }
    }
}

fn short_id() -> String {
    Uuid::new_v4().simple().to_string()[..12].to_string()
}

fn short_node_id() -> String {
    Uuid::new_v4().simple().to_string()[..8].to_string()
}

/// Deterministic FNV-1a 64-bit hash so distinct working directories never collide
/// onto the same session folder (e.g. `/a/b-c` vs `/a/b/c`).
fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

pub fn session_slug_for(cwd: &Path) -> String {
    let readable: String = cwd
        .to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    let trimmed = readable.trim_matches('-');
    let prefix: String = trimmed.chars().take(64).collect();
    let hash = fnv1a_64(cwd.as_os_str().as_encoded_bytes());
    if prefix.is_empty() {
        format!("root-{hash:016x}")
    } else {
        format!("{prefix}-{hash:016x}")
    }
}

fn legacy_slug_for(cwd: &Path) -> String {
    let readable: String = cwd
        .to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    readable.trim_matches('-').to_string()
}

fn legacy_sessions_dirs(cwd: &Path) -> Result<Vec<PathBuf>> {
    let home = dirs::home_dir().ok_or_else(|| anyhow!("Could not locate home directory"))?;
    let legacy_slug = legacy_slug_for(cwd);
    Ok(vec![
        home.join(".dojo").join("deshi-sessions").join(&legacy_slug),
        home.join(".dojo")
            .join("harness-sessions")
            .join(&legacy_slug),
    ])
}

fn session_header_matches_cwd(path: &Path, expected_cwd: &str) -> bool {
    let Ok(file) = fs::File::open(path) else {
        return false;
    };
    let mut reader = BufReader::new(file);
    let mut raw = Vec::new();
    loop {
        raw.clear();
        match reader.read_until(b'\n', &mut raw) {
            Ok(0) | Err(_) => return false,
            Ok(_) => {
                let Ok(line) = std::str::from_utf8(&raw) else {
                    continue;
                };
                if let Ok(SessionEntry::Header { cwd, .. }) = serde_json::from_str(line) {
                    return cwd == expected_cwd;
                }
            }
        }
    }
}

/// Opens `path` to be read only when it is a regular file under that very name: a link is not followed, a pipe put
/// there holds nobody up, and what was opened is checked, not the name.
pub fn open_regular_no_follow(path: &Path) -> std::io::Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = options.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::other(format!("{} is not a regular file", path.display())));
    }
    Ok(file)
}

/// The `cwd` that the first header of the session file names, read through [`open_regular_no_follow`].
fn header_cwd_no_follow(path: &Path) -> std::io::Result<Option<String>> {
    let mut reader = BufReader::new(open_regular_no_follow(path)?);
    let mut raw = Vec::new();
    loop {
        raw.clear();
        if reader.read_until(b'\n', &mut raw)? == 0 || raw.last() != Some(&b'\n') {
            return Ok(None);
        }
        let entry = std::str::from_utf8(&raw).ok().and_then(|line| serde_json::from_str::<SessionEntry>(line).ok());
        if let Some(SessionEntry::Header { cwd, .. }) = entry {
            return Ok(Some(cwd));
        }
    }
}

/// The file of session `id` for the workspace `cwd`, found as `--session-id` finds one, without making anything:
/// `<dir>/<id>.jsonl` in `session_dir` or the workspace's own folder, else, with no folder given, the same name in a
/// legacy folder whose header names `cwd`. A link, anything but a regular file, or a name that cannot be looked at
/// is an error, and then no legacy folder is tried. Ok(None) when there is no such file.
pub fn existing_session_file(cwd: &Path, session_dir: Option<&Path>, id: &str) -> Result<Option<PathBuf>> {
    let look = |path: &Path| -> Result<bool> {
        match path.symlink_metadata() {
            Ok(m) if m.is_file() => Ok(true),
            Ok(_) => Err(anyhow!("{} is not a regular file", path.display())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Err(e) => Err(anyhow!("{}: {e}", path.display())),
        }
    };
    let path = resolve_session_dir(cwd, session_dir)?.join(format!("{id}.jsonl"));
    if look(&path)? {
        return Ok(Some(path));
    }
    if session_dir.is_none() {
        let cwd_str = cwd.display().to_string();
        for legacy_dir in legacy_sessions_dirs(cwd)? {
            let legacy_path = legacy_dir.join(format!("{id}.jsonl"));
            if look(&legacy_path)? && header_cwd_no_follow(&legacy_path)?.as_deref() == Some(cwd_str.as_str()) {
                return Ok(Some(legacy_path));
            }
        }
    }
    Ok(None)
}

fn resolve_session_dir(cwd: &Path, override_dir: Option<&Path>) -> Result<PathBuf> {
    match override_dir {
        Some(dir) => Ok(dir.to_path_buf()),
        None => sessions_dir_for(cwd),
    }
}

fn sessions_dir_for(cwd: &Path) -> Result<PathBuf> {
    let home = dirs::home_dir().ok_or_else(|| anyhow!("Could not locate home directory"))?;
    Ok(home
        .join(".dojo")
        .join("deshi-sessions")
        .join(session_slug_for(cwd)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn new_sessions_write_one_header_and_resume_keeps_it() {
        let temp = tempdir().unwrap();
        let cwd = temp.path();
        let create = |id: &str| SessionStore::load_or_create_exact_in(cwd, Some(cwd), id, "model", "url").unwrap();
        let (named, messages, resumed) = create("named");
        assert!(!resumed && messages.is_empty());
        assert_eq!(named.id, "named");
        for store in [named, SessionStore::create_in(cwd, Some(cwd), "model", "url").unwrap()] {
            let path = store.path.unwrap();
            let text = fs::read_to_string(&path).unwrap();
            assert!(matches!(serde_json::from_str::<SessionEntry>(&text).unwrap(),
                SessionEntry::Header { id, cwd: dir, model, base_url, .. }
                    if id == store.id && Path::new(&dir) == cwd && model == "model" && base_url == "url"));
            let (_, messages, resumed) = create(&store.id);
            assert!(resumed && messages.is_empty());
            assert_eq!(fs::read_to_string(path).unwrap(), text);
        }
        assert!(SessionStore::ephemeral().path.is_none());
    }

    #[test]
    fn copied_output_survives_deleting_the_original_session() {
        let temp = tempdir().unwrap();
        let mut original = SessionStore::create_in(temp.path(), Some(temp.path()), "model", "url").unwrap();
        let original_path = original.path.clone().unwrap();
        let original_outputs = output_directory(&original_path);
        let mut spill = crate::spill::SpillWriter::new(&original_outputs).unwrap();
        spill.append("full tool output\n").unwrap();
        let reference = spill.finish().unwrap();
        let original_result = ChatMessage::tool_result("call", "bash", format!("original\n{reference}"));
        let compact_result = ChatMessage::tool_result("call", "bash", format!("bounded\n{reference}"));
        original.try_append_message(&original_result).unwrap();
        original.save_compaction(&[compact_result]).unwrap();
        original.try_append_message(&ChatMessage::user("next")).unwrap();

        let (cloned, _) = original.clone_to_new_in(temp.path(), Some(temp.path()), "model", "url").unwrap();
        let (forked, _, _) = original.fork_from_user_node_in("1", temp.path(), Some(temp.path()), "model", "url").unwrap();
        SessionStore::delete_session_file(&original_path).unwrap();
        assert!(!original_outputs.exists());

        for (session, expected) in [(cloned, "bounded"), (forked, "original")] {
            let path = session.path.unwrap();
            let directory = output_directory(&path);
            let (loaded, active) = SessionStore::load_from_path(path).unwrap();
            let copy = fs::read_dir(directory).unwrap().next().unwrap().unwrap().path();
            let link = format!("Full output: {}", copy.display());
            assert!(active[0].content.as_deref().unwrap().starts_with(&format!("{expected}\n{link}")));
            assert!(loaded.transcript()[0].content.as_deref().unwrap().starts_with(&format!("original\n{link}")));
            assert_eq!(fs::read_to_string(copy).unwrap(), "full tool output\n");
        }
    }

    #[test]
    fn assignment_follows_branch_and_retires_on_cancellation() {
        let dir = tempdir().unwrap();
        let mut store = SessionStore::create_in(dir.path(), Some(dir.path()), "model", "url").unwrap();
        store.append_message(&ChatMessage::system("root"));
        let legacy: ChatMessage = serde_json::from_str(r#"{"role":"user","content":"legacy"}"#).unwrap();
        assert!(legacy.source_label().is_none());
        store.append_message(&legacy);
        assert!(store.active_turn_user_node_id().is_none());
        let task = store.append_message(&ChatMessage::input("request", Origin::Delegated));
        store.append_message(&ChatMessage::input("continue", Origin::Hook));
        let leaf = store.append_message(&ChatMessage::input("review only", Origin::Steering));
        let mut view = store.active_messages();
        crate::context::apply_compaction_summary(&mut view, "progress", 0, 4096);
        store.save_compaction(&view).unwrap();
        store.append_message(&ChatMessage::input("cancel", Origin::Retired));
        assert_eq!(store.active_turn_user_node_id(), None);
        let replacement = store.append_message(&ChatMessage::user("replacement"));
        assert_eq!(store.active_turn_user_node_id(), Some(replacement));
        let (mut loaded, _) = SessionStore::load_from_path(store.path.unwrap()).unwrap();
        let branch = loaded.checkout(&leaf).unwrap();
        assert_eq!(loaded.active_turn_user_node_id(), Some(task));
        assert_eq!(branch.iter().filter_map(|m| m.origin).collect::<Vec<_>>(),
                   [Origin::Summary, Origin::Delegated, Origin::Steering]);
    }

    #[test]
    fn compacted_view_stays_on_its_branch() {
        let dir = tempdir().unwrap();
        let mut store = SessionStore::create_in(dir.path(), Some(dir.path()), "model", "url").unwrap();
        let root = store.append_message(&ChatMessage::system("root"));
        let leaf = store.append_message(&ChatMessage::user("before"));
        store.save_compaction(&[ChatMessage::system("root"), ChatMessage::user("summary")]).unwrap();
        store.append_message(&ChatMessage::assistant(Some("after".into()), None));
        assert_eq!(store.active_messages().len(), 3);
        assert_eq!(store.transcript()[1].content.as_deref(), Some("before"));
        store.checkout(&root).unwrap();
        store.append_message(&ChatMessage::user("sibling"));
        let (mut loaded, messages) = SessionStore::load_from_path(store.path.unwrap()).unwrap();
        assert_eq!(messages[1].content.as_deref(), Some("sibling"));
        assert_eq!(loaded.checkout(&leaf).unwrap()[1].content.as_deref(), Some("summary"));
    }

    #[test]
    fn tree_shows_the_request_without_changing_the_transcript() {
        let mut store = SessionStore::ephemeral();
        let wrapped = "<env>\nworkspace\n</env>\n\nfirst request";
        store.append_message(&ChatMessage::user(wrapped));
        let mut current = ChatMessage::user("expanded instructions");
        current.instruction = Some("original request".into());
        store.append_message(&current);
        store.append_message(&ChatMessage::assistant(Some(wrapped.into()), None));
        let tree = store.render_tree();
        assert!(tree.contains("user: first request"), "{tree}");
        assert!(tree.contains("user: original request"));
        assert!(tree.contains("assistant: <env>"));
        assert_eq!(store.transcript()[0].content.as_deref(), Some(wrapped));
    }

    #[test]
    fn supports_branching_session_tree_and_roundtrip() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("tree.jsonl");
        let mut store = SessionStore {
            id: "tree123".into(),
            name: None,
            path: Some(path.clone()),
            nodes: BTreeMap::new(),
            order: Vec::new(),
            leaf_id: None,
            approved_plan: None,
            goal: None,
            checkpoints: Vec::new(),
            undone_checkpoints: HashSet::new(),
            tasks: Vec::new(),
            last_write_error: None,
            compactions: HashMap::new(),
        };
        store
            .append_raw(&SessionEntry::Header {
                id: "tree123".into(),
                created_at: Utc::now(),
                cwd: "/tmp".into(),
                model: "kvist-14b".into(),
                base_url: "http://127.0.0.1:8080/v1".into(),
            })
            .unwrap();
        let sys_id = store.append_message(&ChatMessage::system("sys"));
        let u1 = store.append_message(&ChatMessage::user("first"));
        let _a1 = store.append_message(&ChatMessage::assistant(Some("reply 1".into()), None));

        // Branch back to user message `u1` and create a sibling assistant reply.
        let branched = store.checkout(&u1).unwrap();
        assert_eq!(branched.len(), 2);
        let a2 = store.append_message(&ChatMessage::assistant(Some("reply 2".into()), None));

        let tree_view = store.render_tree();
        assert!(tree_view.contains(&sys_id));
        assert!(tree_view.contains("reply 1"));
        assert!(tree_view.contains("reply 2"));

        // Reload from disk and verify active leaf reconstructs the branched path.
        let (loaded, msgs) = SessionStore::load_from_path(path).unwrap();
        assert_eq!(loaded.leaf_id.as_deref(), Some(a2.as_str()));
        assert_eq!(msgs.len(), 3);
        assert_eq!(msgs[2].content.as_deref(), Some("reply 2"));
    }

    #[test]
    fn list_sessions_skips_directory_named_jsonl_without_hanging() {
        let dir = tempdir().unwrap();
        // Probe P6: a directory named *.jsonl previously caused an infinite EISDIR loop.
        fs::create_dir(dir.path().join("evil.jsonl")).unwrap();

        let valid_path = dir.path().join("good123.jsonl");
        let mut store = SessionStore {
            id: "good123".into(),
            name: None,
            path: Some(valid_path),
            nodes: BTreeMap::new(),
            order: Vec::new(),
            leaf_id: None,
            approved_plan: None,
            goal: None,
            checkpoints: Vec::new(),
            undone_checkpoints: HashSet::new(),
            tasks: Vec::new(),
            last_write_error: None,
            compactions: HashMap::new(),
        };
        store
            .append_raw(&SessionEntry::Header {
                id: "good123".into(),
                created_at: Utc::now(),
                cwd: "/tmp".into(),
                model: "kvist-14b".into(),
                base_url: "http://127.0.0.1:8080/v1".into(),
            })
            .unwrap();
        store.append_message(&ChatMessage::system("sys"));

        let list = SessionStore::list_sessions_in_dir(dir.path()).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].id, "good123");
        assert_eq!(list[0].messages, 1);

        // load_from_path also refuses a directory cleanly instead of hanging or failing opaquely.
        assert!(SessionStore::load_from_path(dir.path().join("evil.jsonl")).is_err());
    }

    #[test]
    fn load_from_path_skips_invalid_utf8_and_malformed_lines() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("corrupt.jsonl");
        let mut store = SessionStore {
            id: "corrupt1".into(),
            name: None,
            path: Some(path.clone()),
            nodes: BTreeMap::new(),
            order: Vec::new(),
            leaf_id: None,
            approved_plan: None,
            goal: None,
            checkpoints: Vec::new(),
            undone_checkpoints: HashSet::new(),
            tasks: Vec::new(),
            last_write_error: None,
            compactions: HashMap::new(),
        };
        store
            .append_raw(&SessionEntry::Header {
                id: "corrupt1".into(),
                created_at: Utc::now(),
                cwd: "/tmp".into(),
                model: "kvist-14b".into(),
                base_url: "http://127.0.0.1:8080/v1".into(),
            })
            .unwrap();
        store.append_message(&ChatMessage::system("sys"));

        // Inject raw invalid UTF-8 bytes and truncated JSON into the middle of the log.
        {
            let mut f = OpenOptions::new().append(true).open(&path).unwrap();
            f.write_all(b"\xff\xfe\xfd not valid utf-8\n").unwrap();
            f.write_all(b"{truncated json\n").unwrap();
        }
        store.append_message(&ChatMessage::user("still readable"));

        let (_loaded, msgs) = SessionStore::load_from_path(path).unwrap();
        assert_eq!(msgs.len(), 2);
        assert_eq!(msgs[0].content.as_deref(), Some("sys"));
        assert_eq!(msgs[1].content.as_deref(), Some("still readable"));
    }

    #[test]
    fn checkout_and_reset_to_root_persist_leaf_marker_across_reload() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("leaf.jsonl");
        let mut store = SessionStore {
            id: "leaf1".into(),
            name: None,
            path: Some(path.clone()),
            nodes: BTreeMap::new(),
            order: Vec::new(),
            leaf_id: None,
            approved_plan: None,
            goal: None,
            checkpoints: Vec::new(),
            undone_checkpoints: HashSet::new(),
            tasks: Vec::new(),
            last_write_error: None,
            compactions: HashMap::new(),
        };
        store
            .append_raw(&SessionEntry::Header {
                id: "leaf1".into(),
                created_at: Utc::now(),
                cwd: "/tmp".into(),
                model: "kvist-14b".into(),
                base_url: "http://127.0.0.1:8080/v1".into(),
            })
            .unwrap();
        let sys_id = store.append_message(&ChatMessage::system("sys"));
        let u1 = store.append_message(&ChatMessage::user("turn 1"));
        let _a1 = store.append_message(&ChatMessage::assistant(Some("reply 1".into()), None));

        // Checkout `u1` and reload WITHOUT writing any new message: branch choice must survive.
        store.checkout(&u1).unwrap();
        let (reloaded, msgs) = SessionStore::load_from_path(path.clone()).unwrap();
        assert_eq!(reloaded.leaf_id.as_deref(), Some(u1.as_str()));
        assert_eq!(msgs.len(), 2);
        assert_eq!(msgs[1].content.as_deref(), Some("turn 1"));

        // `/clear` (`reset_to_root`) also persists leaf marker back to root.
        store.reset_to_root();
        assert!(store.last_write_error.is_none());
        let (cleared, cleared_msgs) = SessionStore::load_from_path(path).unwrap();
        assert_eq!(cleared.leaf_id.as_deref(), Some(sys_id.as_str()));
        assert_eq!(cleared_msgs.len(), 1);
        assert_eq!(cleared_msgs[0].content.as_deref(), Some("sys"));
    }

    #[test]
    fn session_slug_distinguishes_ambiguous_paths() {
        let s1 = session_slug_for(Path::new("/a/b-c"));
        let s2 = session_slug_for(Path::new("/a/b/c"));
        assert_ne!(s1, s2);
        assert_eq!(s1, session_slug_for(Path::new("/a/b-c")));
    }

    #[test]
    fn write_errors_are_surfaced() {
        let dir = tempdir().unwrap();
        // Pointing session path at an existing directory guarantees OpenOptions::append fails.
        let mut store = SessionStore {
            id: "broken".into(),
            name: None,
            path: Some(dir.path().to_path_buf()),
            nodes: BTreeMap::new(),
            order: Vec::new(),
            leaf_id: None,
            approved_plan: None,
            goal: None,
            checkpoints: Vec::new(),
            undone_checkpoints: HashSet::new(),
            tasks: Vec::new(),
            last_write_error: None,
            compactions: HashMap::new(),
        };
        assert!(store.try_append_message(&ChatMessage::system("sys")).is_err());
        // Failed write must NOT advance in-memory leaf/nodes so later writes cannot point to a missing parent.
        assert!(store.leaf_id.is_none());
        assert!(store.nodes.is_empty());
        assert!(store.order.is_empty());
        assert!(store.try_append_telemetry(&TurnMetrics::default()).is_err());
        assert!(store.try_reset_to_root().is_err());

        // Non-Result convenience methods also record the error without advancing the DAG.
        let _ = store.append_message(&ChatMessage::user("hi"));
        assert!(store.last_write_error.is_some());
        assert!(store.leaf_id.is_none());
        assert!(store.nodes.is_empty());
    }

    #[test]
    fn list_sessions_includes_matching_legacy_and_filters_colliding_cwd() {
        let root = tempdir().unwrap();
        let primary = root.path().join("primary");
        let legacy = root.path().join("legacy");
        fs::create_dir_all(&primary).unwrap();
        fs::create_dir_all(&legacy).unwrap();

        let write_sess = |dir: &Path, id: &str, cwd: &str| {
            let mut s = SessionStore {
                id: id.into(),
                name: None,
                path: Some(dir.join(format!("{id}.jsonl"))),
                nodes: BTreeMap::new(),
                order: Vec::new(),
                leaf_id: None,
                approved_plan: None,
            goal: None,
                checkpoints: Vec::new(),
                undone_checkpoints: HashSet::new(),
                tasks: Vec::new(),
                last_write_error: None,
            compactions: HashMap::new(),
            };
            s.append_raw(&SessionEntry::Header {
                id: id.into(),
                created_at: Utc::now(),
                cwd: cwd.into(),
                model: "kvist-14b".into(),
                base_url: "http://127.0.0.1:8080/v1".into(),
            })
            .unwrap();
            s.append_message(&ChatMessage::system("sys"));
        };

        write_sess(&primary, "new1", "/a/b-c");
        write_sess(&legacy, "old_match", "/a/b-c");
        write_sess(&legacy, "old_collide", "/a/b/c");
        // Duplicate id in legacy should not shadow primary.
        write_sess(&legacy, "new1", "/a/b-c");

        let found = SessionStore::list_sessions_in_dirs(&primary, &[legacy], "/a/b-c").unwrap();
        let ids: Vec<&str> = found.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(ids.len(), 2);
        assert!(ids.contains(&"new1"));
        assert!(ids.contains(&"old_match"));
        assert!(!ids.contains(&"old_collide"));
    }

    #[test]
    fn abandoned_branch_messages_collects_only_nodes_after_common_ancestor() {
        let mut store = SessionStore::ephemeral();
        let sys_id = store.append_message(&ChatMessage::system("sys"));
        let u1_id = store.append_message(&ChatMessage::user("common turn"));
        let _a1_id = store.append_message(&ChatMessage::assistant(Some("branch A reply".into()), None));
        let _u2_id = store.append_message(&ChatMessage::user("branch A follow-up"));

        // Switching back to u1 abandons [branch A reply, branch A follow-up], not common turn or sys.
        let abandoned = store.abandoned_branch_messages(&u1_id).unwrap();
        let texts: Vec<&str> = abandoned
            .iter()
            .filter_map(|m| m.content.as_deref())
            .collect();
        assert_eq!(texts, vec!["branch A reply", "branch A follow-up"]);

        // Checkout u1 and create branch B; switching to sys_id abandons common turn + branch B.
        store.checkout(&u1_id).unwrap();
        let b1_id = store.append_message(&ChatMessage::assistant(Some("branch B reply".into()), None));
        // Staying on current leaf abandons nothing.
        assert!(store.abandoned_branch_messages(&b1_id).unwrap().is_empty());
        let abandoned_to_sys = store.abandoned_branch_messages(&sys_id).unwrap();
        let texts2: Vec<&str> = abandoned_to_sys
            .iter()
            .filter_map(|m| m.content.as_deref())
            .collect();
        assert_eq!(texts2, vec!["common turn", "branch B reply"]);
    }

    #[test]
    fn resolves_numeric_user_node_ids_without_losing_message_numbers() {
        let mut session = SessionStore::ephemeral();
        for id in ["01234567", "98765432"] {
            session.nodes.insert(id.into(), SessionNode {
                id: id.into(),
                parent_id: session.leaf_id.clone(),
                timestamp: Utc::now(),
                message: ChatMessage::user(id),
            });
            session.leaf_id = Some(id.into());
        }
        assert_eq!(session.resolve_user_node("1").unwrap(), "01234567");
        assert_eq!(session.resolve_user_node("2").unwrap(), "98765432");
        assert_eq!(session.resolve_user_node("01").unwrap(), "01234567");
        assert_eq!(session.resolve_user_node("987").unwrap(), "98765432");
        assert_eq!(session.resolve_user_node("98765432").unwrap(), "98765432");
        assert!(session.resolve_user_node("+0").is_err());
    }

    #[test]
    fn session_name_clone_fork_from_user_import_and_custom_dir() {
        let work = tempdir().unwrap();
        let sdir = tempdir().unwrap();
        let ext_dir = tempdir().unwrap();

        // Create session in custom --session-dir and set display name.
        let mut s = SessionStore::create_in(
            work.path(),
            Some(sdir.path()),
            "kvist-14b",
            "http://127.0.0.1:8080/v1",
        )
        .unwrap();
        s.try_set_name("Auth Refactor").unwrap();
        s.try_append_message(&ChatMessage::system("sys")).unwrap();
        s.try_append_message(&ChatMessage::user("first question")).unwrap();
        s.try_append_message(&ChatMessage::assistant(Some("first answer".into()), None))
            .unwrap();
        s.try_append_message(&ChatMessage::user("second question")).unwrap();
        s.try_append_message(&ChatMessage::assistant(Some("second answer".into()), None))
            .unwrap();

        // Lookup by display name and by explicit file path.
        let (by_name, msgs_name) =
            SessionStore::load_by_prefix_in(work.path(), Some(sdir.path()), "auth refactor")
                .unwrap();
        assert_eq!(by_name.id, s.id);
        assert_eq!(by_name.name.as_deref(), Some("Auth Refactor"));
        assert_eq!(msgs_name.len(), 5);

        let spath = s.path.clone().unwrap();
        let (by_path, _) = SessionStore::load_by_path_or_id_in(
            work.path(),
            Some(sdir.path()),
            spath.to_str().unwrap(),
        )
        .unwrap();
        assert_eq!(by_path.id, s.id);

        // /clone duplicates the full active branch into a new session ID.
        let (cloned, cloned_msgs) = s
            .clone_to_new_in(
                work.path(),
                Some(sdir.path()),
                "kvist-14b",
                "http://127.0.0.1:8080/v1",
            )
            .unwrap();
        assert_ne!(cloned.id, s.id);
        assert_eq!(cloned_msgs.len(), 5);

        // /fork from user message #2 copies only history strictly before "second question"
        // and returns "second question" as the editable prompt.
        let (forked, forked_msgs, prompt) = s
            .fork_from_user_node_in(
                "2",
                work.path(),
                Some(sdir.path()),
                "kvist-14b",
                "http://127.0.0.1:8080/v1",
            )
            .unwrap();
        assert_ne!(forked.id, s.id);
        assert_eq!(prompt, "second question");
        assert_eq!(forked_msgs.len(), 3);
        assert_eq!(forked_msgs[2].content.as_deref(), Some("first answer"));

        // /import copies an external JSONL session preserving its ID and refuses duplicate overwrite.
        let imported_src = ext_dir.path().join("ext999.jsonl");
        fs::copy(&spath, &imported_src).unwrap();
        // Rewrite header id so it doesn't collide with `s.id` in `sdir`.
        let content = fs::read_to_string(&imported_src)
            .unwrap()
            .replace(&s.id, "ext999");
        fs::write(&imported_src, content).unwrap();

        let (imported, imported_msgs) =
            SessionStore::import_from_path_in(&imported_src, work.path(), Some(sdir.path()))
                .unwrap();
        assert_eq!(imported.id, "ext999");
        assert_eq!(imported_msgs.len(), 5);
        // Second import of same ID into same dir must fail (no silent overwrite).
        assert!(
            SessionStore::import_from_path_in(&imported_src, work.path(), Some(sdir.path()))
                .is_err()
        );
        // Importing a non-session garbage file must be rejected.
        let garbage = ext_dir.path().join("not-a-session.txt");
        fs::write(&garbage, "hello world\nnot json\n").unwrap();
        assert!(
            SessionStore::import_from_path_in(&garbage, work.path(), Some(sdir.path())).is_err()
        );
    }

    #[test]
    fn clone_and_resume_preserve_origins_snapshots_and_exclude_synthetic_nodes_from_fork() {
        let dir = tempdir().unwrap();
        let mut store =
            SessionStore::create_in(dir.path(), Some(dir.path()), "model", "url").unwrap();
        store.append_message(&ChatMessage::system("sys"));

        let mut owner1 = ChatMessage::user("<env>\ncwd: /tmp\n</env>\n\nFIRST_OWNER_TASK");
        owner1.instruction = Some("FIRST_OWNER_TASK".into());
        owner1.assignment_id = Some("assign-1".into());
        store.append_message(&owner1);
        store.append_message(&ChatMessage::assistant(Some("ok 1".into()), None));

        // Synthetic / non-owner messages that `/fork` must never list as owner prompts:
        store.append_message(&ChatMessage::input(
            "[Deshi] Generation interrupted (length).",
            Origin::Retry,
        ));
        store.append_message(&ChatMessage::input("hook note", Origin::Hook));
        store.append_message(&ChatMessage::input(
            "[Branch summary from previous branch] Historical note",
            Origin::Context,
        ));
        store.append_message(&ChatMessage::input(
            "[from: peer-1] unverified relay",
            Origin::Unverified,
        ));
        store.append_message(&ChatMessage::input(
            "[from: lead] delegated ticket",
            Origin::Delegated,
        ));
        store.append_message(&ChatMessage::input(
            "[Deshi] Previous assignment cancelled.",
            Origin::Retired,
        ));

        let mut owner2 = ChatMessage::input("SECOND_OWNER_STEER", Origin::Steering);
        owner2.assignment_id = Some("assign-2".into());
        store.append_message(&owner2);

        let mut compacted_view = store.active_messages();
        crate::context::apply_compaction_summary(&mut compacted_view, "checkpoint", 0, 4096);
        store.save_compaction(&compacted_view).unwrap();

        let owner3 = ChatMessage::input("THIRD_OWNER_FOLLOWUP", Origin::FollowUp);
        store.append_message(&owner3);

        // Both ephemeral clone and disk clone+resume preserve DAG transcript origins and active snapshots.
        let (eph_clone, eph_active) = store.clone_ephemeral();
        let (disk_clone, disk_active) = store
            .clone_to_new_in(dir.path(), Some(dir.path()), "model", "url")
            .unwrap();
        let (resumed, resumed_active) =
            SessionStore::load_from_path(disk_clone.path.clone().unwrap()).unwrap();

        let expected_transcript_origins: Vec<Option<Origin>> =
            store.transcript().into_iter().map(|m| m.origin).collect();
        assert_eq!(
            eph_clone.transcript().into_iter().map(|m| m.origin).collect::<Vec<_>>(),
            expected_transcript_origins
        );
        assert_eq!(
            resumed.transcript().into_iter().map(|m| m.origin).collect::<Vec<_>>(),
            expected_transcript_origins
        );

        let expected_active_origins: Vec<Option<Origin>> =
            store.active_messages().into_iter().map(|m| m.origin).collect();
        assert_eq!(
            eph_active.iter().map(|m| m.origin).collect::<Vec<_>>(),
            expected_active_origins
        );
        assert_eq!(
            disk_active.iter().map(|m| m.origin).collect::<Vec<_>>(),
            expected_active_origins
        );
        assert_eq!(
            resumed_active.iter().map(|m| m.origin).collect::<Vec<_>>(),
            expected_active_origins
        );

        // `/fork` (`active_user_nodes` + `fork_from_user_node_in`) exposes strictly the 3 owner
        // prompts using clean `instruction` text where present.
        let prompts: Vec<String> = resumed
            .active_user_nodes()
            .into_iter()
            .map(|(_, text)| text)
            .collect();
        assert_eq!(
            prompts,
            vec![
                "FIRST_OWNER_TASK".to_string(),
                "SECOND_OWNER_STEER".to_string(),
                "THIRD_OWNER_FOLLOWUP".to_string(),
            ]
        );
        let (_forked, prior, chosen_prompt) = resumed
            .fork_from_user_node_in("1", dir.path(), Some(dir.path()), "model", "url")
            .unwrap();
        assert_eq!(chosen_prompt, "FIRST_OWNER_TASK");
        assert_eq!(prior.len(), 1);
    }
}
