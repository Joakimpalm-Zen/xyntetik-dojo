//! File checkpoints and undo/restore helpers that follow the session DAG tree.
//!
//! Every successful `edit` or `write` tool execution captures raw file bytes and
//! Unix permissions immediately before (`before`) and after (`after`) the tool
//! runs. Checkpoints attach to the tool-result message node ID and the enclosing
//! user-turn node ID inside [`crate::session::SessionStore`], allowing:
//! - `/undo` to revert the most recent file-modifying turn on the active branch
//!   (and repeated `/undo` calls to step back one turn at a time), and
//! - `/tree <node> --restore-files` (or interactive prompt) to unwind/replay file
//!   changes across any branch transition in the session DAG.

use anyhow::{Context, Result, anyhow};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Component, Path, PathBuf};
use uuid::Uuid;

/// Upper bound on snapshotted file size so huge generated binaries never bloat
/// session JSONL files. Files above this cap are recorded as skipped rather than
/// silently dropped or corrupted.
pub const MAX_CHECKPOINT_FILE_BYTES: usize = 4 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileSnapshot {
    /// Base64-encoded raw file bytes (binary-safe).
    pub content_b64: String,
    /// Optional Unix permission mode bits (e.g. `0o644`, `0o755`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unix_mode: Option<u32>,
}

impl FileSnapshot {
    pub fn from_bytes(bytes: &[u8], unix_mode: Option<u32>) -> Self {
        Self {
            content_b64: base64_encode(bytes),
            unix_mode,
        }
    }

    pub fn decode_bytes(&self) -> Result<Vec<u8>> {
        base64_decode(&self.content_b64)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileCheckpoint {
    /// Unique checkpoint identifier.
    pub id: String,
    /// Session message node ID of the tool result that performed this write/edit.
    pub node_id: String,
    /// Session message node ID of the enclosing user turn (groups multi-edit turns for `/undo`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    /// Tool name (`edit` or `write`).
    pub tool: String,
    /// Stored path (relative to session `cwd` when inside `cwd`, else absolute).
    pub path: String,
    /// Snapshot immediately before the tool ran (`None` = file did not exist).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub before: Option<FileSnapshot>,
    /// Snapshot immediately after the tool ran (`None` = file absent).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after: Option<FileSnapshot>,
    /// Non-empty when snapshot capture was skipped (e.g. exceeded size cap).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_reason: Option<String>,
    pub timestamp: DateTime<Utc>,
}

/// Pre-tool file capture created immediately before `edit` or `write` executes.
#[derive(Debug, Clone)]
pub struct PendingFileCapture {
    pub abs_path: PathBuf,
    pub stored_path: String,
    pub before: Option<FileSnapshot>,
    pub skipped_reason: Option<String>,
}

/// Target state for a single path in a coalesced restore/undo plan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DesiredFileState {
    /// Write the given bytes/mode (`Some`) or remove the file (`None`).
    Apply(Option<FileSnapshot>),
    /// At least one crossed checkpoint skipped snapshot capture for this path.
    Skipped(String),
}

/// Coalesced set of file operations for an `/undo` or `/tree` transition.
#[derive(Debug, Clone, Default)]
pub struct FileTransitionPlan {
    /// Coalesced final desired state per stored path (sorted deterministically).
    pub files: BTreeMap<String, DesiredFileState>,
    /// Expected current on-disk state per stored path right before the transition starts,
    /// used by preflight conflict detection so user edits made after the checkpoint are never
    /// silently overwritten or deleted.
    pub expected: BTreeMap<String, Option<FileSnapshot>>,
    /// Checkpoint IDs that were unwound (reverted to `before`).
    pub unwound_ids: Vec<String>,
    /// Checkpoint IDs that were replayed (advanced to `after`).
    pub replayed_ids: Vec<String>,
    /// Turn identifier being undone (populated for `/undo`).
    pub turn_id: Option<String>,
}

impl FileTransitionPlan {
    pub fn is_empty(&self) -> bool {
        self.files.is_empty()
    }

    pub fn actionable_count(&self) -> usize {
        self.files
            .values()
            .filter(|v| matches!(v, DesiredFileState::Apply(_)))
            .count()
    }
}

/// Outcome returned after applying a [`FileTransitionPlan`] to disk.
#[derive(Debug, Clone, Default)]
pub struct FileRestoreReport {
    pub restored: Vec<String>,
    pub removed: Vec<String>,
    pub skipped: Vec<(String, String)>,
}

impl FileRestoreReport {
    pub fn total_applied(&self) -> usize {
        self.restored.len() + self.removed.len()
    }

    pub fn summary_line(&self) -> String {
        let mut parts = Vec::new();
        for p in &self.restored {
            parts.push(format!("restored {p}"));
        }
        for p in &self.removed {
            parts.push(format!("removed {p}"));
        }
        for (p, reason) in &self.skipped {
            parts.push(format!("skipped {p} ({reason})"));
        }
        if parts.is_empty() {
            "no file changes".to_string()
        } else {
            parts.join(", ")
        }
    }
}

/// Resolves a stored or raw tool path relative to `cwd` and normalizes `.` / `..`.
pub fn resolve_and_normalize_path(cwd: &Path, raw: &str) -> PathBuf {
    let p = Path::new(raw);
    let joined = if p.is_absolute() {
        p.to_path_buf()
    } else {
        cwd.join(p)
    };
    normalize_lexical(&joined)
}

/// Computes the canonical stored path string (relative to `cwd` when inside `cwd`,
/// otherwise normalized absolute path).
pub fn stored_path_for(cwd: &Path, abs_path: &Path) -> String {
    let norm_cwd = normalize_lexical(cwd);
    let norm_abs = normalize_lexical(abs_path);
    if let Ok(rel) = norm_abs.strip_prefix(&norm_cwd) {
        rel.to_string_lossy().to_string()
    } else {
        norm_abs.to_string_lossy().to_string()
    }
}

fn normalize_lexical(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    out.push(comp);
                }
            }
            other => out.push(other),
        }
    }
    out
}

/// Captures file state right before `edit` or `write` executes.
pub fn capture_before(cwd: &Path, raw_path: &str) -> PendingFileCapture {
    let abs_path = resolve_and_normalize_path(cwd, raw_path);
    let stored_path = stored_path_for(cwd, &abs_path);
    let (before, skipped_reason) = read_snapshot_bounded(&abs_path, MAX_CHECKPOINT_FILE_BYTES);
    PendingFileCapture {
        abs_path,
        stored_path,
        before,
        skipped_reason,
    }
}

/// Completes a checkpoint after a mutating tool succeeds, returning `None` if the
/// file bytes and mode did not change and no capture error occurred.
pub fn finish_capture(
    pending: PendingFileCapture,
    node_id: impl Into<String>,
    turn_id: Option<String>,
    tool: impl Into<String>,
) -> Option<FileCheckpoint> {
    let (after, after_skip) = read_snapshot_bounded(&pending.abs_path, MAX_CHECKPOINT_FILE_BYTES);
    let skipped_reason = pending.skipped_reason.or(after_skip);

    if skipped_reason.is_none() && pending.before == after {
        return None;
    }

    Some(FileCheckpoint {
        id: Uuid::new_v4().simple().to_string()[..12].to_string(),
        node_id: node_id.into(),
        turn_id,
        tool: tool.into(),
        path: pending.stored_path,
        before: if skipped_reason.is_some() {
            None
        } else {
            pending.before
        },
        after: if skipped_reason.is_some() {
            None
        } else {
            after
        },
        skipped_reason,
        timestamp: Utc::now(),
    })
}

fn read_snapshot_bounded(path: &Path, max_bytes: usize) -> (Option<FileSnapshot>, Option<String>) {
    let meta = match fs::metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return (None, None),
        Err(e) => {
            return (
                None,
                Some(format!("failed to stat file for checkpoint: {e}")),
            );
        }
    };
    if !meta.is_file() {
        return (None, Some("target is not a regular file".to_string()));
    }
    if meta.len() as usize > max_bytes {
        return (
            None,
            Some(format!(
                "file exceeds {} MiB checkpoint limit",
                max_bytes / (1024 * 1024)
            )),
        );
    }
    match fs::read(path) {
        Ok(bytes) => {
            let mode = unix_mode_from_meta(&meta);
            (Some(FileSnapshot::from_bytes(&bytes, mode)), None)
        }
        Err(e) => (
            None,
            Some(format!("failed to read file for checkpoint: {e}")),
        ),
    }
}

#[cfg(unix)]
fn unix_mode_from_meta(meta: &fs::Metadata) -> Option<u32> {
    use std::os::unix::fs::PermissionsExt;
    Some(meta.permissions().mode() & 0o7777)
}

#[cfg(not(unix))]
fn unix_mode_from_meta(_meta: &fs::Metadata) -> Option<u32> {
    None
}

/// Builds a plan to undo the most recent non-undone file-modifying turn on the
/// active branch (`active_node_ids` ordered from root to current leaf).
pub fn plan_undo_last_turn(
    active_node_ids: &[String],
    checkpoints: &[FileCheckpoint],
    undone_ids: &HashSet<String>,
) -> FileTransitionPlan {
    let active_pos: BTreeMap<&str, usize> = active_node_ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();

    // Collect active, non-undone checkpoints ordered by (branch depth, original sequence).
    let mut active_cps: Vec<(usize, usize, &FileCheckpoint)> = checkpoints
        .iter()
        .enumerate()
        .filter_map(|(seq, cp)| {
            if undone_ids.contains(&cp.id) {
                return None;
            }
            let depth = *active_pos.get(cp.node_id.as_str())?;
            Some((depth, seq, cp))
        })
        .collect();
    active_cps.sort_by_key(|(depth, seq, _)| (*depth, *seq));

    let Some((_, _, last_cp)) = active_cps.last() else {
        return FileTransitionPlan::default();
    };

    let target_turn_id = last_cp.turn_id.clone();
    let target_node_id = last_cp.node_id.clone();

    let mut plan = FileTransitionPlan {
        turn_id: target_turn_id.clone().or_else(|| Some(target_node_id.clone())),
        ..Default::default()
    };

    // Walk in reverse chronological order across all checkpoints in that turn.
    for (_, _, cp) in active_cps.iter().rev() {
        let same_group = match &target_turn_id {
            Some(tid) => cp.turn_id.as_deref() == Some(tid.as_str()),
            None => cp.node_id == target_node_id,
        };
        if !same_group {
            continue;
        }
        plan.unwound_ids.push(cp.id.clone());
        apply_checkpoint_to_plan(&mut plan.files, &mut plan.expected, cp, false);
    }

    plan
}

/// Builds a coalesced file transition plan for moving from `current_branch` (root..=cur)
/// to `target_branch` (root..=target).
///
/// - Nodes strictly after the lowest common ancestor on `current_branch` are unwound
///   in reverse order (applying `before`), skipping checkpoints already reverted by `/undo`.
/// - Nodes strictly after the lowest common ancestor on `target_branch` are replayed
///   in forward order (applying `after`), which also clears any earlier `/undo` mark.
pub fn plan_tree_transition(
    current_branch: &[String],
    target_branch: &[String],
    checkpoints: &[FileCheckpoint],
    undone_ids: &HashSet<String>,
) -> FileTransitionPlan {
    let common_len = current_branch
        .iter()
        .zip(target_branch.iter())
        .take_while(|(a, b)| a == b)
        .count();

    let unwind_nodes = &current_branch[common_len..];
    let replay_nodes = &target_branch[common_len..];

    let mut by_node: BTreeMap<&str, Vec<&FileCheckpoint>> = BTreeMap::new();
    for cp in checkpoints {
        by_node.entry(cp.node_id.as_str()).or_default().push(cp);
    }

    let mut plan = FileTransitionPlan::default();

    // 1. Unwind old branch from current leaf back toward LCA.
    for node_id in unwind_nodes.iter().rev() {
        if let Some(cps) = by_node.get(node_id.as_str()) {
            for cp in cps.iter().rev() {
                if undone_ids.contains(&cp.id) {
                    continue;
                }
                plan.unwound_ids.push(cp.id.clone());
                apply_checkpoint_to_plan(&mut plan.files, &mut plan.expected, cp, false);
            }
        }
    }

    // 2. Replay target branch from child of LCA forward to target leaf.
    for node_id in replay_nodes {
        if let Some(cps) = by_node.get(node_id.as_str()) {
            for cp in cps {
                plan.replayed_ids.push(cp.id.clone());
                apply_checkpoint_to_plan(&mut plan.files, &mut plan.expected, cp, true);
            }
        }
    }

    plan
}

fn apply_checkpoint_to_plan(
    files: &mut BTreeMap<String, DesiredFileState>,
    expected: &mut BTreeMap<String, Option<FileSnapshot>>,
    cp: &FileCheckpoint,
    use_after: bool,
) {
    if let Some(reason) = &cp.skipped_reason {
        files.insert(cp.path.clone(), DesiredFileState::Skipped(reason.clone()));
        return;
    }
    if matches!(files.get(&cp.path), Some(DesiredFileState::Skipped(_))) {
        // Once a path has a skipped gap on the unwind leg, don't overwrite it unless
        // we are replaying a complete `after` snapshot over it.
        if !use_after {
            return;
        }
    }
    // The first non-skipped checkpoint touching `cp.path` defines what we expect on disk
    // right now before the transition begins (`cp.after` when unwinding, `cp.before` when replaying).
    expected.entry(cp.path.clone()).or_insert_with(|| {
        if use_after {
            cp.before.clone()
        } else {
            cp.after.clone()
        }
    });
    let state = if use_after {
        cp.after.clone()
    } else {
        cp.before.clone()
    };
    files.insert(cp.path.clone(), DesiredFileState::Apply(state));
}

fn snapshots_content_match(a: &Option<FileSnapshot>, b: &Option<FileSnapshot>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(x), Some(y)) => x.content_b64 == y.content_b64,
        _ => false,
    }
}

fn write_snapshot_to_path(abs: &Path, snap: &Option<FileSnapshot>) -> Result<()> {
    match snap {
        None => match fs::remove_file(abs) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(e.into()),
        },
        Some(s) => {
            let bytes = s.decode_bytes()?;
            if let Some(parent) = abs.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent)?;
                }
            }
            fs::write(abs, &bytes)?;
            apply_unix_mode(abs, s.unix_mode)?;
            Ok(())
        }
    }
}

/// Holds the pre-transition filesystem snapshots captured during [`apply_transition_with_rollback`]
/// so a caller can revert exact original file states if a subsequent step (such as persisting
/// a session leaf checkout) fails.
pub struct TransitionRollback {
    applied_originals: Vec<(String, PathBuf, Option<FileSnapshot>)>,
}

impl TransitionRollback {
    /// Restores every modified path back to its exact pre-transition state, returning an
    /// error listing any paths that could not be restored.
    pub fn rollback(self) -> Result<()> {
        let mut failures = Vec::new();
        for (stored_path, abs, original) in self.applied_originals.iter().rev() {
            if let Err(e) = write_snapshot_to_path(abs, original) {
                failures.push(format!("{stored_path}: {e}"));
            }
        }
        if failures.is_empty() {
            Ok(())
        } else {
            Err(anyhow!(
                "workspace rollback incomplete for: {}",
                failures.join(", ")
            ))
        }
    }
}

/// Applies a [`FileTransitionPlan`] to the filesystem rooted at `cwd`.
///
/// Preflights all target paths against `plan.expected` before touching any file so external
/// user edits made after the checkpoint are never silently overwritten or deleted. If a write
/// fails mid-transition, already-applied files are rolled back to their pre-transition state.
pub fn apply_transition(cwd: &Path, plan: &FileTransitionPlan) -> Result<FileRestoreReport> {
    let (report, _) = apply_transition_with_rollback(cwd, plan)?;
    Ok(report)
}

/// Like [`apply_transition`], but also returns a [`TransitionRollback`] handle containing the
/// exact pre-transition file snapshots so callers can roll back cleanly if a later step fails.
pub fn apply_transition_with_rollback(
    cwd: &Path,
    plan: &FileTransitionPlan,
) -> Result<(FileRestoreReport, TransitionRollback)> {
    enum PreparedOp {
        Skip(String, String),
        Remove {
            stored_path: String,
            abs: PathBuf,
            original: Option<FileSnapshot>,
        },
        Write {
            stored_path: String,
            abs: PathBuf,
            bytes: Vec<u8>,
            unix_mode: Option<u32>,
            original: Option<FileSnapshot>,
        },
    }

    let mut ops = Vec::with_capacity(plan.files.len());
    let mut conflicts = Vec::new();

    // 1. Preflight every path (conflict check + snapshot decoding) before mutating disk.
    for (stored_path, desired) in &plan.files {
        match desired {
            DesiredFileState::Skipped(reason) => {
                ops.push(PreparedOp::Skip(stored_path.clone(), reason.clone()));
            }
            DesiredFileState::Apply(target_snap) => {
                let abs = resolve_and_normalize_path(cwd, stored_path);
                let (current, read_err) = read_snapshot_bounded(&abs, MAX_CHECKPOINT_FILE_BYTES);
                if let Some(err) = read_err {
                    conflicts.push(format!("{stored_path} (could not inspect current state: {err})"));
                    continue;
                }
                if let Some(expected_snap) = plan.expected.get(stored_path) {
                    if !snapshots_content_match(&current, expected_snap) {
                        let detail = match (&current, expected_snap) {
                            (None, Some(_)) => "file was deleted outside Deshi",
                            (Some(_), None) => "file was created outside Deshi",
                            (Some(_), Some(_)) => "file has local edits made after the checkpoint",
                            (None, None) => "",
                        };
                        conflicts.push(format!("{stored_path} ({detail})"));
                        continue;
                    }
                }
                match target_snap {
                    None => ops.push(PreparedOp::Remove {
                        stored_path: stored_path.clone(),
                        abs,
                        original: current,
                    }),
                    Some(snap) => {
                        let bytes = snap.decode_bytes().with_context(|| {
                            format!("failed to decode checkpoint snapshot for '{stored_path}'")
                        })?;
                        ops.push(PreparedOp::Write {
                            stored_path: stored_path.clone(),
                            abs,
                            bytes,
                            unix_mode: snap.unix_mode,
                            original: current,
                        });
                    }
                }
            }
        }
    }

    if !conflicts.is_empty() {
        return Err(anyhow!(
            "Restore aborted due to workspace conflicts (no files were modified):\n  - {}",
            conflicts.join("\n  - ")
        ));
    }

    // 2. Apply prepared operations with best-effort rollback if a later operation fails.
    let mut report = FileRestoreReport::default();
    let mut applied_originals: Vec<(String, PathBuf, Option<FileSnapshot>)> = Vec::new();

    for op in ops {
        match op {
            PreparedOp::Skip(stored_path, reason) => {
                report.skipped.push((stored_path, reason));
            }
            PreparedOp::Remove {
                stored_path,
                abs,
                original,
            } => {
                let res = match fs::remove_file(&abs) {
                    Ok(()) => Ok(()),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
                    Err(e) => Err(anyhow!("failed to remove '{}': {e}", abs.display())),
                };
                if let Err(err) = res {
                    return Err(rollback_applied(err, &applied_originals));
                }
                applied_originals.push((stored_path.clone(), abs, original));
                report.removed.push(stored_path);
            }
            PreparedOp::Write {
                stored_path,
                abs,
                bytes,
                unix_mode,
                original,
            } => {
                let res: Result<()> = (|| {
                    if let Some(parent) = abs.parent() {
                        if !parent.as_os_str().is_empty() {
                            fs::create_dir_all(parent).with_context(|| {
                                format!(
                                    "failed to create parent directory '{}' during restore",
                                    parent.display()
                                )
                            })?;
                        }
                    }
                    fs::write(&abs, &bytes)
                        .with_context(|| format!("failed to restore file '{}'", abs.display()))?;
                    apply_unix_mode(&abs, unix_mode)?;
                    Ok(())
                })();
                if let Err(err) = res {
                    return Err(rollback_applied(err, &applied_originals));
                }
                applied_originals.push((stored_path.clone(), abs, original));
                report.restored.push(stored_path);
            }
        }
    }

    Ok((
        report,
        TransitionRollback { applied_originals },
    ))
}

fn rollback_applied(
    cause: anyhow::Error,
    applied: &[(String, PathBuf, Option<FileSnapshot>)],
) -> anyhow::Error {
    if applied.is_empty() {
        return cause;
    }
    let mut failed_rollbacks = Vec::new();
    for (stored_path, abs, original) in applied.iter().rev() {
        if let Err(e) = write_snapshot_to_path(abs, original) {
            failed_rollbacks.push(format!("{stored_path}: {e}"));
        }
    }
    if failed_rollbacks.is_empty() {
        anyhow!("{cause} (rolled back {} earlier file change(s))", applied.len())
    } else {
        anyhow!(
            "{cause} (rollback incomplete for: {})",
            failed_rollbacks.join(", ")
        )
    }
}

#[cfg(unix)]
fn apply_unix_mode(path: &Path, mode: Option<u32>) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    if let Some(m) = mode {
        fs::set_permissions(path, fs::Permissions::from_mode(m))
            .with_context(|| format!("failed to restore permissions on '{}'", path.display()))?;
    }
    Ok(())
}

#[cfg(not(unix))]
fn apply_unix_mode(_path: &Path, _mode: Option<u32>) -> Result<()> {
    Ok(())
}

/// Formats a compact list of recorded checkpoints on the active branch for `/undo list`.
pub fn format_active_checkpoints(
    active_node_ids: &[String],
    checkpoints: &[FileCheckpoint],
    undone_ids: &HashSet<String>,
) -> String {
    let active_pos: BTreeMap<&str, usize> = active_node_ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();

    let mut rows: Vec<(usize, usize, &FileCheckpoint)> = checkpoints
        .iter()
        .enumerate()
        .filter_map(|(seq, cp)| {
            let depth = *active_pos.get(cp.node_id.as_str())?;
            Some((depth, seq, cp))
        })
        .collect();
    rows.sort_by_key(|(depth, seq, _)| (*depth, *seq));

    if rows.is_empty() {
        return "No file checkpoints recorded on the active branch.\n".to_string();
    }

    let mut out = String::new();
    for (_, _, cp) in rows {
        let status = if undone_ids.contains(&cp.id) {
            "[undone]"
        } else if cp.skipped_reason.is_some() {
            "[skipped]"
        } else if cp.before.is_none() {
            "[created]"
        } else {
            "[edited]"
        };
        let turn_tag = cp
            .turn_id
            .as_deref()
            .unwrap_or(&cp.node_id);
        let turn_short: String = turn_tag.chars().take(8).collect();
        let node_short: String = cp.node_id.chars().take(8).collect();
        out.push_str(&format!(
            "  {status:<9} turn:{turn_short}  node:{node_short}  {:<5}  {}\n",
            cp.tool, cp.path
        ));
    }
    out
}

fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

fn base64_decode(input: &str) -> Result<Vec<u8>> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }

    let clean: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if clean.len() % 4 != 0 {
        return Err(anyhow!("invalid base64 length {}", clean.len()));
    }
    let mut out = Vec::with_capacity((clean.len() / 4) * 3);
    for chunk in clean.chunks_exact(4) {
        let a = val(chunk[0]).ok_or_else(|| anyhow!("invalid base64 char"))?;
        let b = val(chunk[1]).ok_or_else(|| anyhow!("invalid base64 char"))?;
        out.push((a << 2) | (b >> 4));
        if chunk[2] != b'=' {
            let c = val(chunk[2]).ok_or_else(|| anyhow!("invalid base64 char"))?;
            out.push((b << 4) | (c >> 2));
            if chunk[3] != b'=' {
                let d = val(chunk[3]).ok_or_else(|| anyhow!("invalid base64 char"))?;
                out.push((c << 6) | d);
            }
        } else if chunk[3] != b'=' {
            return Err(anyhow!("invalid base64 padding"));
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn base64_roundtrips_binary_and_padding_lengths() {
        let cases: Vec<Vec<u8>> = vec![
            vec![],
            vec![0],
            vec![1, 2],
            vec![1, 2, 3],
            (0u8..=255u8).collect(),
        ];
        for bytes in cases {
            let enc = base64_encode(&bytes);
            let dec = base64_decode(&enc).unwrap();
            assert_eq!(dec, bytes);
        }
        assert!(base64_decode("abc").is_err());
        assert!(base64_decode("ab=c").is_err());
    }

    #[test]
    fn capture_undo_and_cross_branch_tree_restore_work_end_to_end() {
        let dir = tempdir().unwrap();
        let cwd = dir.path();

        // Initial file on disk.
        let foo = cwd.join("src/foo.rs");
        fs::create_dir_all(foo.parent().unwrap()).unwrap();
        fs::write(&foo, b"v0\n").unwrap();

        // Turn 1 (u1 -> t1): edit src/foo.rs v0 -> v1.
        let p1 = capture_before(cwd, "./src/foo.rs");
        assert_eq!(p1.stored_path, "src/foo.rs");
        fs::write(&foo, b"v1\n").unwrap();
        let cp1 = finish_capture(p1, "t1", Some("u1".into()), "edit").unwrap();

        // Turn 2 on Branch A (u2 -> t2a, t2b): create bar.txt and edit foo.rs v1 -> v2A.
        let bar = cwd.join("bar.txt");
        let p2a = capture_before(cwd, "bar.txt");
        fs::write(&bar, b"branch A new file\n").unwrap();
        let cp2a = finish_capture(p2a, "t2a", Some("u2".into()), "write").unwrap();

        let p2b = capture_before(cwd, "src/foo.rs");
        fs::write(&foo, b"v2A\n").unwrap();
        let cp2b = finish_capture(p2b, "t2b", Some("u2".into()), "edit").unwrap();

        // Branch B (u3 -> t3) diverges from t1: edits foo.rs v1 -> v2B (no bar.txt).
        let cp3 = FileCheckpoint {
            id: "cp3".into(),
            node_id: "t3".into(),
            turn_id: Some("u3".into()),
            tool: "edit".into(),
            path: "src/foo.rs".into(),
            before: Some(FileSnapshot::from_bytes(b"v1\n", None)),
            after: Some(FileSnapshot::from_bytes(b"v2B\n", None)),
            skipped_reason: None,
            timestamp: Utc::now(),
        };

        let all_cps = vec![cp1.clone(), cp2a.clone(), cp2b.clone(), cp3.clone()];
        let branch_a = vec![
            "sys".into(),
            "u1".into(),
            "t1".into(),
            "u2".into(),
            "t2a".into(),
            "t2b".into(),
        ];
        let branch_b = vec!["sys".into(), "u1".into(), "t1".into(), "u3".into(), "t3".into()];
        let mut undone = HashSet::new();

        // 1. Switch Branch A -> Branch B: should remove bar.txt and set foo.rs to v2B.
        let plan_ab = plan_tree_transition(&branch_a, &branch_b, &all_cps, &undone);
        let rep_ab = apply_transition(cwd, &plan_ab).unwrap();
        assert_eq!(fs::read_to_string(&foo).unwrap(), "v2B\n");
        assert!(!bar.exists());
        assert_eq!(rep_ab.restored, vec!["src/foo.rs"]);
        assert_eq!(rep_ab.removed, vec!["bar.txt"]);

        // 2. Switch Branch B -> Branch A: should recreate bar.txt and restore foo.rs to v2A.
        let plan_ba = plan_tree_transition(&branch_b, &branch_a, &all_cps, &undone);
        let rep_ba = apply_transition(cwd, &plan_ba).unwrap();
        assert_eq!(fs::read_to_string(&foo).unwrap(), "v2A\n");
        assert_eq!(fs::read_to_string(&bar).unwrap(), "branch A new file\n");
        assert_eq!(rep_ba.restored.len(), 2);

        // 3. First /undo on Branch A: reverts ALL of Turn 2 (removes bar.txt, foo.rs -> v1).
        let undo1 = plan_undo_last_turn(&branch_a, &all_cps, &undone);
        assert_eq!(undo1.turn_id.as_deref(), Some("u2"));
        let rep_u1 = apply_transition(cwd, &undo1).unwrap();
        for id in &undo1.unwound_ids {
            undone.insert(id.clone());
        }
        assert_eq!(fs::read_to_string(&foo).unwrap(), "v1\n");
        assert!(!bar.exists());
        assert_eq!(rep_u1.removed, vec!["bar.txt"]);
        assert_eq!(rep_u1.restored, vec!["src/foo.rs"]);

        // 4. Second /undo on Branch A: steps back to Turn 1 (foo.rs -> v0).
        let undo2 = plan_undo_last_turn(&branch_a, &all_cps, &undone);
        assert_eq!(undo2.turn_id.as_deref(), Some("u1"));
        apply_transition(cwd, &undo2).unwrap();
        for id in &undo2.unwound_ids {
            undone.insert(id.clone());
        }
        assert_eq!(fs::read_to_string(&foo).unwrap(), "v0\n");

        // 5. Third /undo has nothing left.
        let undo3 = plan_undo_last_turn(&branch_a, &all_cps, &undone);
        assert!(undo3.is_empty());
    }

    #[test]
    fn preflight_detects_user_edits_and_aborts_without_modifying_files() {
        let dir = tempdir().unwrap();
        let cwd = dir.path();
        let a = cwd.join("a.txt");
        let b = cwd.join("b.txt");
        fs::write(&a, b"orig_a\n").unwrap();
        fs::write(&b, b"orig_b\n").unwrap();

        let pa = capture_before(cwd, "a.txt");
        fs::write(&a, b"tool_a\n").unwrap();
        let cpa = finish_capture(pa, "t1", Some("u1".into()), "edit").unwrap();

        let pb = capture_before(cwd, "b.txt");
        fs::write(&b, b"tool_b\n").unwrap();
        let cpb = finish_capture(pb, "t2", Some("u1".into()), "edit").unwrap();

        // User manually edits b.txt after the tool call.
        fs::write(&b, b"user_manual_edit\n").unwrap();

        let branch = vec!["sys".into(), "u1".into(), "t1".into(), "t2".into()];
        let plan = plan_undo_last_turn(&branch, &[cpa, cpb], &HashSet::new());
        let err = apply_transition(cwd, &plan).unwrap_err();
        assert!(err.to_string().contains("b.txt"));
        assert!(err.to_string().contains("local edits"));
        // Neither a.txt nor b.txt may be touched when preflight fails.
        assert_eq!(fs::read_to_string(&a).unwrap(), "tool_a\n");
        assert_eq!(fs::read_to_string(&b).unwrap(), "user_manual_edit\n");
    }

    #[cfg(unix)]
    #[test]
    fn partial_apply_failure_rolls_back_earlier_files() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempdir().unwrap();
        let cwd = dir.path();
        let a = cwd.join("a.txt");
        let ro_dir = cwd.join("z_readonly");
        fs::write(&a, b"v0\n").unwrap();
        fs::create_dir(&ro_dir).unwrap();

        let pa = capture_before(cwd, "a.txt");
        fs::write(&a, b"v1\n").unwrap();
        let cpa = finish_capture(pa, "t1", Some("u1".into()), "edit").unwrap();

        // Make z_readonly read-only (0555) so preflight stat("z_readonly/nested.txt") returns
        // NotFound (matching after=None), while writing z_readonly/nested.txt fails with EACCES
        // mid-apply after a.txt has already been reverted!
        fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o555)).unwrap();
        let cpb = FileCheckpoint {
            id: "cp_blocked".into(),
            node_id: "t2".into(),
            turn_id: Some("u1".into()),
            tool: "edit".into(),
            path: "z_readonly/nested.txt".into(),
            before: Some(FileSnapshot::from_bytes(b"old\n", None)),
            after: None,
            skipped_reason: None,
            timestamp: Utc::now(),
        };

        let branch = vec!["sys".into(), "u1".into(), "t1".into(), "t2".into()];
        let plan = plan_undo_last_turn(&branch, &[cpa, cpb], &HashSet::new());
        let err = apply_transition(cwd, &plan).unwrap_err();
        let _ = fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o755));
        assert!(
            err.to_string().contains("rolled back 1 earlier file change(s)"),
            "unexpected error: {err}"
        );
        // a.txt must be rolled back to v1 rather than staying reverted to v0!
        assert_eq!(fs::read_to_string(&a).unwrap(), "v1\n");
    }
}
