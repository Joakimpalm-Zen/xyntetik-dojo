mod menu;
use menu::Menu;
mod layout;
use layout::{Layout, Window};
use crate::context::{format_at_mention, fuzzy_search_files};
use crate::settings::{ComposerAction, Keybindings};
use crate::ui::{Theme, stdin_is_tty, stdout_is_tty, terminal_columns, truncate_ansi};
use anyhow::{Context, Result, anyhow};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use tokio::sync::mpsc;
use uuid::Uuid;

#[cfg(unix)]
static RESIZED: AtomicBool = AtomicBool::new(false);

#[cfg(unix)]
extern "C" fn handle_sigwinch(_sig: libc::c_int) {
    RESIZED.store(true, Ordering::SeqCst);
}

pub fn terminal_size() -> (usize, usize) {
    #[cfg(unix)]
    unsafe {
        let mut ws: libc::winsize = std::mem::zeroed();
        if libc::ioctl(libc::STDOUT_FILENO, libc::TIOCGWINSZ, &mut ws) == 0
            && ws.ws_col > 0
            && ws.ws_row > 0
        {
            return (ws.ws_row as usize, ws.ws_col as usize);
        }
    }
    let cols = terminal_columns();
    let rows = std::env::var("LINES")
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
        .filter(|&r| r > 0)
        .unwrap_or(24);
    (rows, cols)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ComposerEvent {
    Line(String),
    CopyLast,
    PasteImage(String),
    CycleThinking,
    EditExternal(String),
    ToggleToolOutput,
    /// Ctrl+T: show or hide the thinking text of later answers.
    ToggleThinking,
    RecallQueued,
    Interrupted,
    Eof,
}

/// Returns true when an escape-tail sequence represents `Shift+Enter` (Kitty CSI-u or
/// xterm `modifyOtherKeys`).
pub fn is_shift_enter_sequence(seq: &[u8]) -> bool {
    matches!(seq, b"[13;2u" | b"[27;2;13~")
}

/// Control events emitted by the live composer (or programmatically/Dojo bus) while a turn runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LiveInputEvent {
    /// Enter during a run: steer the next model response.
    Steer(String),
    /// Alt+Enter during a run: queue a follow-up for after the active task finishes.
    FollowUp(String),
    /// Dojo bus peer message arriving while a turn runs (lands in the same follow-up queue).
    BusMessage(String),
    /// Alt+Up during a run: return queued messages to the editor buffer.
    RecallQueued,
    /// Escape or Ctrl+C during a run: abort the active stream/turn.
    Stop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LiveEscapeAction {
    Stop,
    AltEnter,
    AltUp,
    HistoryPrev,
    HistoryNext,
    Left,
    Right,
    Home,
    End,
    Delete,
    PageUp,
    PageDown,
    Undo,
    WordLeft,
    WordRight,
    KillLeft,
    KillRight,
    YankPrevious,
    Newline,
    PasteStart,
    PasteEnd,
    Ignore,
}

/// Classifies the escape tail bytes read after `0x1b` during a live run.
pub fn classify_escape_sequence(seq: &[u8]) -> LiveEscapeAction {
    match seq {
        [] => LiveEscapeAction::Stop,
        b"\r" | b"\n" | b"[13;3u" | b"[27;3;13~" => LiveEscapeAction::AltEnter,
        b"[1;3A" | b"[1;9A" | b"\x1b[A" => LiveEscapeAction::AltUp,
        b"[A" | b"OA" => LiveEscapeAction::HistoryPrev,
        b"[B" | b"OB" => LiveEscapeAction::HistoryNext,
        b"[D" | b"OD" => LiveEscapeAction::Left,
        b"[C" | b"OC" => LiveEscapeAction::Right,
        b"[H" | b"OH" | b"[1~" => LiveEscapeAction::Home,
        b"[F" | b"OF" | b"[4~" => LiveEscapeAction::End,
        b"[3~" => LiveEscapeAction::Delete,
        b"b" | b"[1;3D" | b"[1;5D" => LiveEscapeAction::WordLeft,
        b"f" | b"[1;3C" | b"[1;5C" => LiveEscapeAction::WordRight,
        b"\x7f" | b"\x08" => LiveEscapeAction::KillLeft,
        b"d" | b"[3;3~" | b"[3;5~" => LiveEscapeAction::KillRight,
        b"y" => LiveEscapeAction::YankPrevious,
        b"[5~" | b"[5;5~" => LiveEscapeAction::PageUp,
        b"[6~" | b"[6;5~" => LiveEscapeAction::PageDown,
        b"[45;5u" | b"[27;5;45~" => LiveEscapeAction::Undo,
        seq if is_shift_enter_sequence(seq) => LiveEscapeAction::Newline,
        b"[200~" => LiveEscapeAction::PasteStart,
        b"[201~" => LiveEscapeAction::PasteEnd,
        _ => LiveEscapeAction::Ignore,
    }
}

/// Classifies a line submitted from the live composer during a running turn.
/// Dojo bus messages (`[from: ...]`) land in the follow-up queue; `Alt+Enter` queues a follow-up;
/// plain `Enter` steers the next model response.
pub fn classify_submitted_live_line(line: &str, is_alt_enter: bool) -> Option<LiveInputEvent> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    if is_alt_enter {
        Some(LiveInputEvent::FollowUp(trimmed.to_string()))
    } else if trimmed.starts_with("[from: ") {
        Some(LiveInputEvent::BusMessage(trimmed.to_string()))
    } else {
        Some(LiveInputEvent::Steer(trimmed.to_string()))
    }
}

/// Pure line-editing buffer with UTF-8 cursor, word/line kills, and history navigation.
/// Separated from TTY I/O so it is thoroughly unit-testable.
#[derive(Debug, Default)]
pub struct LineBuffer {
    chars: Vec<char>,
    cursor: usize,
    history: Vec<String>,
    history_idx: Option<usize>,
    draft_before_history: String,
    kills: std::collections::VecDeque<Vec<char>>,
    yanked: Option<(usize, usize)>, // ring index and insertion point
    undo: std::collections::VecDeque<(Vec<char>, usize)>,
    typing_at: Option<usize>,
    pasting: bool,
    pasted_into_empty: bool,
}

impl LineBuffer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn text(&self) -> String {
        self.chars.iter().collect()
    }

    pub fn is_empty(&self) -> bool {
        self.chars.is_empty()
    }

    // A paste is one edit. Bound both the number of edits and the total
    // retained text, including when a large draft is loaded from an editor.
    fn checkpoint(&mut self) {
        self.pasted_into_empty = false;
        self.typing_at = None;
        self.yanked = None;
        const MAX_CHARS: usize = 64 * 1024;
        if self.chars.len() > MAX_CHARS {
            self.undo.clear();
            return;
        }
        let mut size = self.chars.len() + self.undo.iter().map(|(text, _)| text.len()).sum::<usize>();
        while size > MAX_CHARS || self.undo.len() >= 40 {
            size -= self.undo.pop_front().unwrap().0.len();
        }
        self.undo.push_back((self.chars.clone(), self.cursor));
    }

    fn undo(&mut self) {
        self.pasted_into_empty = false;
        if let Some((text, cursor)) = self.undo.pop_back() {
            self.chars = text;
            self.cursor = cursor;
            self.history_idx = None;
            self.yanked = None;
            self.typing_at = None;
        }
    }

    fn start_paste(&mut self) {
        self.checkpoint();
        self.pasted_into_empty = self.is_empty();
        self.pasting = true;
    }

    fn reset_edits(&mut self) {
        self.yanked = None;
        self.undo.clear();
        self.pasting = false;
        self.pasted_into_empty = false;
        self.typing_at = None;
    }

    pub fn clear(&mut self) {
        self.reset_edits();
        self.chars.clear();
        self.cursor = 0;
        self.history_idx = None;
        self.draft_before_history.clear();
    }

    pub fn set_text(&mut self, text: &str) {
        self.reset_edits();
        self.chars = text.chars().collect();
        self.cursor = self.chars.len();
        self.history_idx = None;
        self.draft_before_history.clear();
    }

    pub fn push_history(&mut self, entry: &str) {
        let trimmed = entry.trim();
        if trimmed.is_empty() {
            return;
        }
        if self.history.last().map(String::as_str) != Some(trimmed) {
            self.history.push(trimmed.to_string());
            if self.history.len() > 200 {
                self.history.remove(0);
            }
        }
    }

    pub fn insert(&mut self, ch: char) {
        if !self.pasting {
            if self.typing_at != Some(self.cursor) || ch.is_whitespace() {
                self.checkpoint();
            }
            self.typing_at = Some(self.cursor + 1);
        }
        self.history_idx = None;
        self.chars.insert(self.cursor, ch);
        self.cursor += 1;
    }

    pub fn backspace(&mut self) {
        self.yanked = None;
        if self.cursor > 0 {
            self.checkpoint();
            self.history_idx = None;
            self.cursor -= 1;
            self.chars.remove(self.cursor);
        }
    }

    pub fn delete(&mut self) {
        self.yanked = None;
        if self.cursor < self.chars.len() {
            self.checkpoint();
            self.history_idx = None;
            self.chars.remove(self.cursor);
        }
    }

    pub fn move_left(&mut self) {
        self.typing_at = None;
        self.yanked = None;
        if self.cursor > 0 {
            self.cursor -= 1;
        }
    }

    pub fn move_right(&mut self) {
        self.typing_at = None;
        self.yanked = None;
        if self.cursor < self.chars.len() {
            self.cursor += 1;
        }
    }

    fn line_start(&self, pos: usize) -> usize {
        self.chars[..pos].iter().rposition(|&c| c == '\n').map_or(0, |i| i + 1)
    }

    fn line_end(&self, pos: usize) -> usize {
        pos + self.chars[pos..].iter().take_while(|&&c| c != '\n').count()
    }

    pub fn move_home(&mut self) {
        self.typing_at = None;
        self.yanked = None;
        self.cursor = self.line_start(self.cursor);
    }

    pub fn move_end(&mut self) {
        self.typing_at = None;
        self.yanked = None;
        self.cursor = self.line_end(self.cursor);
    }

    fn vertical(&mut self, up: bool) {
        let layout = Layout::new(self, terminal_size().1.saturating_sub(4));
        if let Some(position) = layout.adjacent(self, up) {
            self.cursor = position;
        } else if up {
            self.history_prev();
        } else {
            self.history_next();
        }
    }

    fn word_edge(&self, backwards: bool) -> usize {
        let mut i = self.cursor;
        let mut punctuation = None;
        while let Some(c) = if backwards { self.chars[..i].last() } else { self.chars.get(i) } {
            if c.is_whitespace() {
                if punctuation.is_some() { break; }
            } else {
                let punct = c.is_ascii_punctuation() && *c != '_';
                if *punctuation.get_or_insert(punct) != punct { break; }
            }
            if backwards { i -= 1; } else { i += 1; }
        }
        i
    }

    fn kill(&mut self, edge: usize) {
        if edge == self.cursor { return; }
        self.checkpoint();
        let start = edge.min(self.cursor);
        let removed = self.chars.drain(start..edge.max(self.cursor));
        if removed.len() <= 64 * 1024 {
            self.kills.push_front(removed.collect());
            self.kills.truncate(20);
        } else {
            self.kills.clear();
        }
        self.yanked = None;
        self.history_idx = None;
        self.cursor = start;
    }

    pub fn kill_to_start(&mut self) {
        let start = self.line_start(self.cursor);
        self.kill(if start == self.cursor { start.saturating_sub(1) } else { start });
    }

    pub fn kill_to_end(&mut self) {
        let end = self.line_end(self.cursor);
        self.kill(if end == self.cursor { (end + 1).min(self.chars.len()) } else { end });
    }

    pub fn kill_prev_word(&mut self) {
        self.kill(self.word_edge(true));
    }

    fn yank(&mut self, rotate: bool) {
        if self.kills.is_empty() { return; }
        let (index, start) = if rotate {
            let Some((last, start)) = self.yanked else { return };
            ((last + 1) % self.kills.len(), start)
        } else {
            (0, self.cursor)
        };
        self.checkpoint();
        let text = &self.kills[index];
        self.chars.splice(start..self.cursor, text.iter().copied());
        self.cursor = start + text.len();
        self.history_idx = None;
        self.yanked = Some((index, start));
    }

    fn edit(&mut self, action: LiveEscapeAction) {
        use LiveEscapeAction::*;
        self.typing_at = None;
        if action != YankPrevious { self.yanked = None; }
        match action {
            Left => self.move_left(),
            Right => self.move_right(),
            Home => self.move_home(),
            End => self.move_end(),
            Delete => self.delete(),
            WordLeft | WordRight => self.cursor = self.word_edge(action == WordLeft),
            KillLeft | KillRight => self.kill(self.word_edge(action == KillLeft)),
            YankPrevious => self.yank(true),
            HistoryPrev | HistoryNext => self.vertical(action == HistoryPrev),
            PageUp | PageDown => {
                let (rows, cols) = terminal_size();
                let page = (rows / 3).clamp(1, 10);
                let layout = Layout::new(self, cols.saturating_sub(4));
                if let Some(pos) = layout.offset(self, action == PageUp, page) {
                    self.cursor = pos;
                }
            }
            Undo => self.undo(),
            Newline => self.insert('\n'),
            _ => {}
        }
    }

    pub fn history_prev(&mut self) {
        self.yanked = None;
        if self.history.is_empty() {
            return;
        }
        let next = match self.history_idx {
            None => {
                self.draft_before_history = self.text();
                self.history.len() - 1
            }
            Some(0) => 0,
            Some(i) => i - 1,
        };
        self.reset_edits();
        self.history_idx = Some(next);
        self.chars = self.history[next].chars().collect();
        self.cursor = self.chars.len();
    }

    pub fn history_next(&mut self) {
        self.yanked = None;
        let Some(idx) = self.history_idx else {
            return;
        };
        self.reset_edits();
        if idx + 1 < self.history.len() {
            let next = idx + 1;
            self.reset_edits();
        self.history_idx = Some(next);
            self.chars = self.history[next].chars().collect();
        } else {
            self.history_idx = None;
            self.chars = std::mem::take(&mut self.draft_before_history)
                .chars()
                .collect();
        }
        self.cursor = self.chars.len();
    }

    /// Completes the token ending at `self.cursor`:
    /// - `@query` runs fuzzy workspace file search (`fuzzy_search_files`).
    /// - Otherwise completes filesystem paths relative to `cwd`.
    /// Replaces the token with the unique match (or longest common prefix when multiple match)
    /// and returns the candidate list when multiple matches remain.
    pub fn complete_at_cursor(&mut self, cwd: &Path) -> Vec<String> {
        let mut token_start = self.cursor;
        while token_start > 0 && !self.chars[token_start - 1].is_whitespace() {
            token_start -= 1;
        }
        let token: String = self.chars[token_start..self.cursor].iter().collect();
        if token.is_empty() {
            return Vec::new();
        }

        if let Some(query_raw) = token.strip_prefix('@') {
            let query = query_raw.trim_matches('"');
            let mut matches = fuzzy_search_files(cwd, query, 12);
            matches.retain(|name| !name.chars().any(char::is_control));
            if matches.is_empty() {
                return Vec::new();
            }
            if matches.len() == 1 {
                let replacement = format_at_mention(&matches[0]);
                self.replace_span(token_start, self.cursor, &replacement);
                return Vec::new();
            }
            let lcp = longest_common_prefix(&matches);
            if lcp.len() > query.len()
                && lcp
                    .to_ascii_lowercase()
                    .starts_with(&query.to_ascii_lowercase())
            {
                let replacement = format_at_mention(&lcp);
                self.replace_span(token_start, self.cursor, &replacement);
            }
            return matches;
        }

        let matches = complete_fs_path(cwd, &token);
        if matches.is_empty() {
            return Vec::new();
        }
        if matches.len() == 1 {
            self.replace_span(token_start, self.cursor, &matches[0]);
            return Vec::new();
        }
        let lcp = longest_common_prefix(&matches);
        if lcp.len() > token.len() {
            self.replace_span(token_start, self.cursor, &lcp);
        }
        matches
    }

    fn replace_span(&mut self, start: usize, end: usize, replacement: &str) {
        self.checkpoint();
        let rep_chars: Vec<char> = replacement.chars().collect();
        let new_cursor = start + rep_chars.len();
        self.chars.splice(start..end, rep_chars);
        self.cursor = new_cursor;
        self.history_idx = None;
    }
}

fn longest_common_prefix(items: &[String]) -> String {
    let Some(first) = items.first() else {
        return String::new();
    };
    let mut prefix: Vec<char> = first.chars().collect();
    for item in &items[1..] {
        let mut common = 0usize;
        for (a, b) in prefix.iter().zip(item.chars()) {
            if *a == b {
                common += 1;
            } else {
                break;
            }
        }
        prefix.truncate(common);
        if prefix.is_empty() {
            break;
        }
    }
    prefix.into_iter().collect()
}

/// Lists filesystem path completions for `token` relative to `cwd` (skipping `.git`).
pub fn complete_fs_path(cwd: &Path, token: &str) -> Vec<String> {
    let (dir_prefix, file_prefix) = match token.rfind('/') {
        Some(idx) => (&token[..=idx], &token[idx + 1..]),
        None => ("", token),
    };
    let search_dir = if dir_prefix.is_empty() {
        cwd.to_path_buf()
    } else if Path::new(dir_prefix).is_absolute() {
        PathBuf::from(dir_prefix)
    } else {
        cwd.join(dir_prefix)
    };
    let Ok(rd) = fs::read_dir(&search_dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in rd.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name == ".git" || name.chars().any(char::is_control) {
            continue;
        }
        if file_prefix.is_empty() && name.starts_with('.') {
            continue;
        }
        if !name.starts_with(file_prefix) {
            continue;
        }
        let is_dir = entry.file_type().map(|ft| ft.is_dir()).unwrap_or(false);
        let mut candidate = format!("{dir_prefix}{name}");
        if is_dir {
            candidate.push('/');
        }
        out.push(candidate);
    }
    out.sort();
    out.truncate(12);
    out
}

/// Opens `initial_text` in `$VISUAL` / `$EDITOR` (falling back to `vi`) and returns the edited text.
pub fn open_in_external_editor(initial_text: &str) -> Result<String> {
    let editor = std::env::var("VISUAL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| std::env::var("EDITOR").ok().filter(|s| !s.trim().is_empty()))
        .unwrap_or_else(|| "vi".to_string());
    open_in_editor_with_cmd(&editor, initial_text)
}

/// Minimal POSIX-style word splitter for `$VISUAL` / `$EDITOR` (supports single/double
/// quotes and backslash escapes so commands like `code --wait` or `sh -c '...'` work).
fn split_editor_command(input: &str) -> Result<Vec<String>> {
    let mut args = Vec::new();
    let mut current = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut chars = input.chars().peekable();
    let mut started = false;

    while let Some(c) = chars.next() {
        if in_single {
            if c == '\'' {
                in_single = false;
            } else {
                current.push(c);
            }
        } else if in_double {
            if c == '"' {
                in_double = false;
            } else if c == '\\' {
                if let Some(next) = chars.next() {
                    current.push(next);
                }
            } else {
                current.push(c);
            }
        } else {
            match c {
                '\'' => {
                    in_single = true;
                    started = true;
                }
                '"' => {
                    in_double = true;
                    started = true;
                }
                '\\' => {
                    started = true;
                    if let Some(next) = chars.next() {
                        current.push(next);
                    }
                }
                ch if ch.is_whitespace() => {
                    if started || !current.is_empty() {
                        args.push(std::mem::take(&mut current));
                        started = false;
                    }
                }
                ch => {
                    current.push(ch);
                    started = true;
                }
            }
        }
    }
    if in_single || in_double {
        return Err(anyhow!("Unclosed quote in editor command: '{input}'"));
    }
    if started || !current.is_empty() {
        args.push(current);
    }
    if args.is_empty() {
        return Err(anyhow!("Empty editor command"));
    }
    Ok(args)
}

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Runs an external editor command string (supports flags like `code --wait`) on a temp file
/// seeded with `initial_text`, returning the saved contents. Cleans up the temp file on all paths.
pub fn open_in_editor_with_cmd(editor_cmd: &str, initial_text: &str) -> Result<String> {
    open_in_editor_in(editor_cmd, initial_text, &std::env::temp_dir())
}

fn open_in_editor_in(editor_cmd: &str, initial_text: &str, temp_dir: &Path) -> Result<String> {
    let parts = split_editor_command(editor_cmd)?;
    let tmp_path = temp_dir.join(format!(
        "deshi-prompt-{}.md",
        &Uuid::new_v4().simple().to_string()[..10]
    ));
    let mut opts = fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts
        .open(&tmp_path)
        .with_context(|| format!("Failed creating temp prompt file {}", tmp_path.display()))?;
    let _cleanup = TempFileGuard(tmp_path.clone());
    f.write_all(initial_text.as_bytes())
        .with_context(|| format!("Failed writing temp prompt file {}", tmp_path.display()))?;
    f.flush()?;
    drop(f);

    let status = Command::new(&parts[0])
        .args(&parts[1..])
        .arg(&tmp_path)
        .status()
        .with_context(|| format!("Failed launching editor '{}'", parts[0]))?;

    let edited = fs::read_to_string(&tmp_path).unwrap_or_else(|_| initial_text.to_string());

    if !status.success() {
        return Err(anyhow!(
            "Editor '{}' exited with status {}",
            parts[0],
            status
        ));
    }
    Ok(edited.trim_end_matches(&['\r', '\n'][..]).to_string())
}

/// The same layout paints the idle prompt and the live draft during a turn.
#[derive(Clone)]
struct Dock {
    theme: Theme,
    rows: usize,
    cols: usize,
    statusline: String,
    task_lines: Vec<String>,
    extra_rows: usize,
    menu_rows: usize,
}

/// Keep native scrollback above the input field without using an alternate screen.
pub struct PinnedComposer {
    enabled: bool,
    dock: Dock,
    buffer: LineBuffer,
    keybindings: Keybindings,
    commands: Vec<(String, String)>,
    menu: Menu,
    cwd: PathBuf,
}

impl Dock {
    fn dock_top_row(&self) -> usize {
        self.rows.saturating_sub(3 + self.extra_rows)
    }

    fn input_row(&self) -> usize {
        if self.rows < 8 { self.rows } else { self.dock_top_row() + 1 }
    }

    fn dock_bottom_row(&self) -> usize {
        self.rows.saturating_sub(1 + self.menu_rows)
    }

    fn status_row(&self) -> usize {
        self.rows
    }

    fn task_panel_rows(&self) -> usize {
        if self.rows < 12 {
            0
        } else {
            self.task_lines.len().min(4)
        }
    }

    fn scroll_bottom(&self) -> usize {
        if self.rows < 8 {
            return self.rows.saturating_sub(1).max(1);
        }
        self.rows
            .saturating_sub(4 + self.extra_rows + self.task_panel_rows())
            .max(1)
    }

    /// Reflow can move the old dock anywhere below the chat cursor. Clear from
    /// that cursor, then scroll just enough to reserve the new rows. IND keeps
    /// the column intact even in the middle of a streamed line.
    fn reserve(&self) {
        print!("\x1b7\x1b[r\x1b8\x1b[J");
        if self.rows >= 3 {
            let room = if self.rows < 8 { 1 } else { 4 + self.extra_rows + self.task_panel_rows() };
            print!("{}\x1b[{room}A\x1b7\x1b[1;{}r\x1b8", "\x1bD".repeat(room), self.scroll_bottom());
        }
        let _ = io::stdout().flush();
    }

    fn window(&self, buffer: &LineBuffer) -> Window {
        let limit = if self.rows < 8 { 1 } else { (self.rows / 3).min(10) };
        let width = self.cols.saturating_sub(4);
        let mut window = Layout::new(buffer, width).window(buffer, limit);
        // Keep enough of a long bus paste visible for Dojo to check the
        // complete draft before pressing Enter. Never mark a partial paste.
        if window.clipped && limit >= 2 && buffer.pasted_into_empty && !buffer.pasting
            && buffer.cursor == buffer.chars.len() && buffer.chars.starts_with(&['[', 'f', 'r', 'o', 'm', ':', ' '])
        {
            let text = buffer.text();
            let digest = ring::digest::digest(&ring::digest::SHA256, text.as_bytes());
            let hex: String = digest.as_ref()[..10].iter().map(|b| format!("{b:02x}")).collect();
            let marker = format!("[paste {} {hex}]", text.len());
            if marker.len() <= width {
                window.lines[0] = marker;
                window.clipped = false;
            }
        }
        window
    }

    fn draw_lines(&self, window: &Window, continuation: bool) {
        let prefix = self.theme.blue(if continuation || window.clipped { "…" } else { "❯" });
        for (i, text) in window.lines.iter().enumerate() {
            let mark = if i == 0 { prefix.as_str() } else { " " };
            print!("\x1b[{};1H\x1b[2K{mark} {text}", self.input_row() + i);
        }
    }

    /// Dojo recognizes a pane's input by the context marker. Refit the cached
    /// status on resize, even when the agent has not sent a new status yet.
    fn fitted_status(&self, width: usize) -> String {
        let normal = truncate_ansi(&self.statusline, width);
        if normal.contains("ctx ") || normal.starts_with("Deshi ·") {
            return normal;
        }
        let Some((prefix, context)) = self.statusline.split_once("ctx ") else { return normal };
        let Some((_, mode)) = prefix.split_once("mode:") else { return normal };
        let mode = mode.split([' ', '\x1b']).next().unwrap_or_default();
        let label = truncate_ansi(mode, width.saturating_sub(8));
        truncate_ansi(&format!("{label} · ctx {context}"), width)
    }

    /// Draws the bottom dock (top rule, input, bottom rule, statusline) while
    /// preserving the chat viewport cursor position via DECSC/DECRC (`\x1b7` / `\x1b8`).
    fn draw(&self, buffer: &LineBuffer, busy: bool) {
        if self.rows < 8 {
            print!("\x1b7");
            self.draw_lines(&self.window(buffer), false);
            print!("\x1b8");
            let _ = io::stdout().flush();
            return;
        }
        let w = self.cols.saturating_sub(1);
        let rule = self.theme.dim(&"─".repeat(w));
        let fitted_status = self.fitted_status(w);
        let input_preview = if busy && buffer.is_empty() {
            format!(
                "{} {}",
                self.theme.magenta("●"),
                self.theme.dim("working… (Ctrl+C to cancel)")
            )
        } else {
            let vis = self.window(buffer).lines.remove(0);
            format!("{} {vis}", self.theme.blue("❯"))
        };
        let panel_rows = self.task_panel_rows();
        let panel_start = self.dock_top_row().saturating_sub(panel_rows);
        print!("\x1b7");
        for (i, line) in self.task_lines.iter().take(panel_rows).enumerate() {
            let row = panel_start + i;
            let fitted = truncate_ansi(line, w);
            print!("\x1b[{row};1H\x1b[2K{fitted}");
        }
        print!(
            "\x1b[{};1H\x1b[2K{}\
             \x1b[{};1H\x1b[2K{}\
             \x1b[{};1H\x1b[2K{}\
             \x1b[{};1H\x1b[2K{}\
             \x1b8",
            self.dock_top_row(),
            rule,
            self.input_row(),
            truncate_ansi(&input_preview, w),
            self.dock_bottom_row(),
            rule,
            self.status_row(),
            fitted_status,
        );
        let _ = io::stdout().flush();
    }

    fn resized(&mut self) -> bool {
        #[cfg(unix)]
        let resized = RESIZED.swap(false, Ordering::SeqCst);
        #[cfg(not(unix))]
        let resized = false;
        let size = terminal_size();
        let changed = resized || size != (self.rows, self.cols);
        (self.rows, self.cols) = size;
        changed
    }
}

impl PinnedComposer {
    pub fn new(theme: Theme) -> Self {
        Self::new_with_keybindings(theme, Keybindings::default())
    }

    pub fn new_with_keybindings(theme: Theme, keybindings: Keybindings) -> Self {
        let enabled = stdin_is_tty() && stdout_is_tty() && theme.color;
        let (rows, cols) = terminal_size();
        let mut this = Self {
            enabled: enabled && rows >= 8,
            dock: Dock { theme, rows, cols, statusline: String::new(), task_lines: Vec::new(), extra_rows: 0, menu_rows: 0 },
            buffer: LineBuffer::new(),
            keybindings,
            commands: Vec::new(),
            menu: Menu::default(),
            cwd: std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")),
        };
        if this.enabled {
            #[cfg(unix)]
            unsafe {
                libc::signal(libc::SIGWINCH, handle_sigwinch as *const () as libc::sighandler_t);
            }
            this.init_viewport();
        }
        this
    }

    pub fn set_commands(&mut self, commands: Vec<(String, String)>) {
        self.commands = commands;
    }

    pub fn set_keybindings(&mut self, keybindings: Keybindings) {
        self.keybindings = keybindings;
    }

    pub fn set_cwd(&mut self, cwd: PathBuf) {
        self.cwd = cwd;
    }

    pub fn insert_image_marker(&mut self, text: &str) {
        self.buffer.start_paste();
        for ch in text.chars() { self.buffer.insert(ch); }
        self.buffer.pasting = false;
        self.buffer.pasted_into_empty = false;
    }

    pub fn set_prefill(&mut self, text: &str) {
        self.buffer.set_text(text);
    }

    /// Temporarily releases the pinned scroll region while an external full-screen `$EDITOR` runs.
    pub fn suspend_for_external(&self) {
        if self.enabled {
            print!("\x1b[r\x1b[{};1H\n", self.dock.rows);
            let _ = io::stdout().flush();
        }
    }

    /// Re-initializes the pinned scroll region after an external `$EDITOR` exits.
    pub fn resume_after_external(&mut self) {
        if self.enabled {
            self.init_viewport();
        }
    }

    /// Starts a background raw-mode reader keeping the composer live while an agent turn runs.
    /// Returns `None` when not attached to an interactive TTY composer.
    #[cfg(unix)]
    pub fn start_live_turn(
        &mut self,
        tx: mpsc::UnboundedSender<LiveInputEvent>,
    ) -> Option<LiveComposerHandle> {
        if !self.enabled {
            return None;
        }
        let stop = Arc::new(AtomicBool::new(false));
        let (pause, wake_read_fd) = LivePauseControl::new_with_wake_pipe();
        let draft = Arc::new(Mutex::new(LineBuffer::new()));
        if !self.buffer.is_empty() {
            if let Ok(mut guard) = draft.lock() {
                guard.set_text(&self.buffer.text());
            }
            self.buffer.clear();
        }
        let mut dock = self.dock.clone();
        let keybindings = self.keybindings.clone();
        let stop_bg = stop.clone();
        let pause_bg = pause.clone();
        let draft_bg = draft.clone();

        let join = std::thread::spawn(move || {
            let _exit_guard = ReaderExitGuard(pause_bg.clone());
            let mut orig: libc::termios = unsafe { std::mem::zeroed() };
            if unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut orig) } != 0 {
                return;
            }
            let enter_raw = |orig: &libc::termios| {
                let mut raw = *orig;
                raw.c_lflag &= !(libc::ECHO | libc::ICANON | libc::ISIG | libc::IEXTEN);
                raw.c_iflag &= !(libc::IXON | libc::ICRNL);
                raw.c_cc[libc::VMIN] = 1;
                raw.c_cc[libc::VTIME] = 0;
                unsafe {
                    libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw);
                }
                print!("\x1b[?2004h");
                let _ = io::stdout().flush();
            };
            let restore_cooked = |orig: &libc::termios| {
                print!("\x1b[?2004l");
                let _ = io::stdout().flush();
                unsafe {
                    libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, orig);
                }
            };

            enter_raw(&orig);
            let raw_active = std::cell::Cell::new(true);

            let paint_live_input = |buf: &LineBuffer| {
                // Keep cursor saves and restores together with respect to streaming output.
                let _out = io::stdout().lock();
                let resized = dock.resized();
                let window = dock.window(buf);
                if resized || dock.extra_rows != window.lines.len() - 1 {
                    dock.extra_rows = window.lines.len() - 1;
                    dock.reserve();
                    dock.draw(buf, true);
                }
                print!("\x1b7");
                dock.draw_lines(&window, false);
                print!("\x1b8");
                let _ = io::stdout().flush();
            };

            run_live_reader_loop(
                libc::STDIN_FILENO,
                wake_read_fd,
                stop_bg,
                pause_bg,
                draft_bg,
                tx,
                keybindings,
                || {
                    if raw_active.get() {
                        restore_cooked(&orig);
                        raw_active.set(false);
                    }
                },
                || {
                    if !raw_active.get() {
                        enter_raw(&orig);
                        raw_active.set(true);
                    }
                },
                paint_live_input,
            );

            if dock.extra_rows > 0 {
                dock.extra_rows = 0;
                dock.reserve();
            }
            if raw_active.get() {
                restore_cooked(&orig);
            }
        });

        Some(LiveComposerHandle {
            stop,
            pause,
            draft,
            join: Some(join),
        })
    }

    #[cfg(not(unix))]
    pub fn start_live_turn(
        &mut self,
        _tx: mpsc::UnboundedSender<LiveInputEvent>,
    ) -> Option<LiveComposerHandle> {
        None
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled
    }

    pub fn update_tasks(&mut self, lines: Vec<String>) {
        let old_rows = self.dock.task_panel_rows();
        self.dock.task_lines = lines;
        if self.enabled {
            if self.dock.resized() || old_rows != self.dock.task_panel_rows() {
                self.dock.reserve();
            }
            self.dock.draw(&self.buffer, false);
        }
    }

    fn init_viewport(&mut self) {
        (self.dock.rows, self.dock.cols) = terminal_size();
        self.dock.reserve();
        self.dock.draw(&self.buffer, true);
    }

    pub fn sync_resize(&mut self, at_prompt: bool) {
        if self.enabled && self.dock.resized() {
            self.dock.reserve();
            self.dock.draw(&self.buffer, !at_prompt);
        }
    }

    pub fn update_status(&mut self, statusline: String, busy: bool) {
        self.dock.statusline = statusline;
        if self.enabled {
            if self.dock.resized() {
                self.dock.reserve();
            }
            self.dock.draw(&self.buffer, busy);
        }
    }

    fn paint_input(&mut self, continuation: bool) {
        let resized = self.dock.resized();
        let window = self.dock.window(&self.buffer);
        let room = self.dock.rows.saturating_sub(6 + self.dock.task_panel_rows() + window.lines.len());
        let choices = self.menu.rows(room.min(5));
        let extra = window.lines.len() - 1 + choices.len();
        if resized || self.dock.extra_rows != extra || self.dock.menu_rows != choices.len() {
            // Recover the saved chat cursor before changing the scrolling region.
            print!("\x1b8");
            self.dock.extra_rows = extra;
            self.dock.menu_rows = choices.len();
            self.dock.reserve();
            self.dock.draw(&self.buffer, false);
            print!("\x1b7");
        }
        self.dock.draw_lines(&window, continuation);
        for (i, (selected, name, help)) in choices.enumerate() {
            let row = self.dock.dock_bottom_row() + i + 1;
            let label = if selected { self.dock.theme.bold_cyan(&format!("→ {name}")) }
                else { format!("  {name}") };
            let text = format!("{label}  {}", self.dock.theme.dim(help));
            let fitted = truncate_ansi(&text, self.dock.cols.saturating_sub(1));
            print!("\x1b[{row};1H\x1b[2K{fitted}");
        }
        print!("\x1b[{};{}H", self.dock.input_row() + window.row, 3 + window.column);
        let _ = io::stdout().flush();
    }

    pub fn push_history(&mut self, line: &str) {
        self.buffer.push_history(line);
    }

    /// Reads one line in raw mode inside the pinned bottom composer box.
    /// Restores the chat viewport cursor before returning so all subsequent output streams ABOVE the box.
    #[cfg(unix)]
    pub fn read_line(&mut self, continuation: bool) -> ComposerEvent {
        struct RawModeGuard(libc::termios);
        impl Drop for RawModeGuard {
            fn drop(&mut self) {
                unsafe {
                    let _ = libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &self.0);
                }
                // Disable bracketed paste
                print!("\x1b[?2004l");
                let _ = io::stdout().flush();
            }
        }

        // A terminal can send Enter as soon as the dock appears. Disable
        // CR-to-LF translation first, or the first Enter inserts a newline.
        let mut orig: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut orig) } != 0 {
            return ComposerEvent::Eof;
        }
        let mut raw = orig;
        raw.c_iflag &= !(libc::IXON | libc::ICRNL);
        raw.c_lflag &= !(libc::ICANON | libc::ECHO | libc::ECHOE | libc::ECHOK | libc::ECHONL | libc::ISIG | libc::IEXTEN);
        raw.c_cc[libc::VMIN] = 1;
        raw.c_cc[libc::VTIME] = 0;
        if unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw) } != 0 {
            return ComposerEvent::Eof;
        }
        let _guard = RawModeGuard(orig);

        self.sync_resize(true);
        // Save the chat cursor position, paint the full dock, then move cursor into the input row.
        self.dock.draw(&self.buffer, false);
        print!("\x1b7\x1b[?2004h");
        self.paint_input(continuation);

        let mut utf8_buf: Vec<u8> = Vec::with_capacity(4);

        let result = loop {
            if RESIZED.load(Ordering::SeqCst) {
                print!("\x1b8");
                self.sync_resize(true);
                print!("\x1b7");
                self.paint_input(continuation);
            }

            let mut pfd = libc::pollfd {
                fd: libc::STDIN_FILENO,
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut pfd, 1, 100) };
            if ready <= 0 || RESIZED.load(Ordering::SeqCst) {
                continue;
            }
            let mut b: u8 = 0;
            let n = unsafe {
                libc::read(libc::STDIN_FILENO, &mut b as *mut u8 as *mut libc::c_void, 1)
            };
            if n <= 0 {
                break ComposerEvent::Eof;
            }

            // Inside bracketed paste, accumulate characters until `\x1b[201~`.
            if self.buffer.pasting {
                if b == 0x1b {
                    let seq = read_escape_tail();
                    if seq == b"[201~" {
                        self.buffer.pasting = false;
                        self.paint_input(continuation);
                    }
                    continue;
                }
                if b == b'\r' || b == b'\n' {
                    self.buffer.insert('\n');
                } else {
                    push_utf8_byte(&mut utf8_buf, b, &mut self.buffer);
                }
                continue;
            }

            let mut refresh_menu = true;
            match b {
                b'\r' if self.menu.moved => {
                    // Fill the selected entry for review. Only an explicit submit runs it.
                    self.menu.accept(&mut self.buffer);
                }
                b'\n' => self.buffer.insert('\n'),
                0x16 if self.keybindings.resolve_ctrl_byte(b).is_none() => break ComposerEvent::PasteImage(self.buffer.text()),
                0x1f => self.buffer.undo(),
                0x19 if self.keybindings.resolve_ctrl_byte(b).is_none() => self.buffer.yank(false),
                b'\r' => {
                    let line = self.buffer.text();
                    self.buffer.clear();
                    break ComposerEvent::Line(line);
                }
                0x03 => {
                    // Ctrl+C
                    self.buffer.clear();
                    break ComposerEvent::Interrupted;
                }
                0x04 => {
                    // Ctrl+D: EOF on empty buffer, forward delete otherwise
                    if self.buffer.is_empty() {
                        break ComposerEvent::Eof;
                    } else {
                        self.buffer.delete();
                    }
                }
                0x09 => {
                    if self.menu.active() {
                        self.menu.accept(&mut self.buffer);
                        self.menu = Menu::default();
                    } else {
                        self.menu = Menu::paths(&mut self.buffer, &self.cwd);
                    }
                    refresh_menu = false;
                }
                0x7f | 0x08 => {
                    // Both DEL (0x7f) and BS (^H / 0x08) delete backwards cleanly!
                    self.buffer.backspace();
                }
                b if (0x01..=0x1a).contains(&b) => {
                    if let Some(action) = self.keybindings.resolve_ctrl_byte(b) {
                        match action {
                            ComposerAction::CopyLast => break ComposerEvent::CopyLast,
                            ComposerAction::EditExternal => {
                                let draft = self.buffer.text();
                                break ComposerEvent::EditExternal(draft);
                            }
                            ComposerAction::ToggleToolOutput => {
                                break ComposerEvent::ToggleToolOutput;
                            }
                            ComposerAction::ToggleThinking => break ComposerEvent::ToggleThinking,
                            ComposerAction::Home => self.buffer.move_home(),
                            ComposerAction::End => self.buffer.move_end(),
                            ComposerAction::Left => self.buffer.move_left(),
                            ComposerAction::Right => self.buffer.move_right(),
                            ComposerAction::KillToStart => self.buffer.kill_to_start(),
                            ComposerAction::KillToEnd => self.buffer.kill_to_end(),
                            ComposerAction::KillPrevWord => self.buffer.kill_prev_word(),
                            ComposerAction::HistoryPrev => self.buffer.history_prev(),
                            ComposerAction::HistoryNext => self.buffer.history_next(),
                            ComposerAction::CycleThinking => break ComposerEvent::CycleThinking,
                        }
                    }
                }
                0x1b => {
                    let seq = read_escape_tail();
                    match classify_escape_sequence(&seq) {
                        LiveEscapeAction::AltUp => break ComposerEvent::RecallQueued,
                        LiveEscapeAction::PasteStart | LiveEscapeAction::Stop => {
                            if seq == b"[200~" {
                                self.buffer.start_paste();
                            }
                            self.menu = Menu::default();
                            refresh_menu = false;
                        }
                        action @ (LiveEscapeAction::HistoryPrev | LiveEscapeAction::HistoryNext)
                            if self.menu.active() => {
                            self.menu.step(action == LiveEscapeAction::HistoryPrev);
                            refresh_menu = false;
                        }
                        LiveEscapeAction::Ignore if seq == b"[Z" => break ComposerEvent::CycleThinking,
                        action => self.buffer.edit(action),
                    }
                }
                b if b >= 0x20 => {
                    push_utf8_byte(&mut utf8_buf, b, &mut self.buffer);
                }
                _ => {}
            }
            if refresh_menu {
                self.menu = Menu::commands(&self.buffer, &self.commands);
            }
            self.paint_input(continuation);
        };

        drop(_guard);
        // Restore chat cursor into the scrolling viewport above the dock.
        print!("\x1b8");
        self.menu = Menu::default();
        if self.dock.extra_rows > 0 {
            self.dock.menu_rows = 0;
            self.dock.extra_rows = 0;
            self.dock.reserve();
        }
        let _ = io::stdout().flush();
        self.dock.draw(&self.buffer, false);
        result
    }

    #[cfg(not(unix))]
    pub fn read_line(&mut self, _continuation: bool) -> ComposerEvent {
        ComposerEvent::Eof
    }
}

impl Drop for PinnedComposer {
    fn drop(&mut self) {
        if self.enabled {
            // Reset scroll region and move cursor cleanly to the bottom row so the shell resumes normally.
            print!("\x1b[r\x1b[{};1H\n", self.dock.rows);
            let _ = io::stdout().flush();
        }
    }
}

#[derive(Default)]
struct PauseState {
    pause_requested: bool,
    reader_paused: bool,
    reader_stopped: bool,
}

/// Coordinates deterministic ownership handoff between the background live-input reader
/// and interactive prompts (`ask_user`, permission prompts). Calling [`request_pause_and_wait`]
/// wakes the reader immediately and blocks until the reader has restored cooked mode and
/// parked; dropping the returned [`LivePauseGuard`] resumes the reader.
pub struct LivePauseControl {
    state: Mutex<PauseState>,
    cvar: Condvar,
    #[cfg(unix)]
    wake_write: Mutex<Option<std::os::fd::OwnedFd>>,
}

/// RAII guard keeping the live-input reader parked until the interactive prompt finishes.
pub struct LivePauseGuard {
    control: Arc<LivePauseControl>,
}

impl Drop for LivePauseGuard {
    fn drop(&mut self) {
        self.control.resume();
    }
}

struct ReaderExitGuard(Arc<LivePauseControl>);

impl Drop for ReaderExitGuard {
    fn drop(&mut self) {
        self.0.mark_stopped();
    }
}

impl LivePauseControl {
    #[cfg(unix)]
    fn new_with_wake_pipe() -> (Arc<Self>, Option<std::os::fd::OwnedFd>) {
        use std::os::fd::FromRawFd;
        let mut fds = [-1 as libc::c_int; 2];
        let (read_fd, write_fd) = if unsafe { libc::pipe(fds.as_mut_ptr()) } == 0 {
            for fd in fds {
                unsafe {
                    let flags = libc::fcntl(fd, libc::F_GETFL);
                    if flags >= 0 {
                        libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
                    }
                    let fd_flags = libc::fcntl(fd, libc::F_GETFD);
                    if fd_flags >= 0 {
                        libc::fcntl(fd, libc::F_SETFD, fd_flags | libc::FD_CLOEXEC);
                    }
                }
            }
            unsafe {
                (
                    Some(std::os::fd::OwnedFd::from_raw_fd(fds[0])),
                    Some(std::os::fd::OwnedFd::from_raw_fd(fds[1])),
                )
            }
        } else {
            (None, None)
        };
        (
            Arc::new(Self {
                state: Mutex::new(PauseState::default()),
                cvar: Condvar::new(),
                wake_write: Mutex::new(write_fd),
            }),
            read_fd,
        )
    }

    /// Creates a control handle for deterministic tests without a TTY.
    pub fn new_for_test() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(PauseState::default()),
            cvar: Condvar::new(),
            #[cfg(unix)]
            wake_write: Mutex::new(None),
        })
    }

    fn wake_reader(&self) {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            if let Ok(guard) = self.wake_write.lock() {
                if let Some(fd) = guard.as_ref() {
                    let byte: u8 = 1;
                    unsafe {
                        libc::write(fd.as_raw_fd(), &byte as *const u8 as *const libc::c_void, 1);
                    }
                }
            }
        }
    }

    /// Requests the live reader to yield stdin and blocks until the reader acknowledges
    /// that it has exited polling and parked (or stopped).
    pub fn request_pause_and_wait(self: &Arc<Self>) -> LivePauseGuard {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.pause_requested = true;
        drop(st);
        self.wake_reader();

        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        while !st.reader_paused && !st.reader_stopped {
            st = self.cvar.wait(st).unwrap_or_else(|e| e.into_inner());
        }
        LivePauseGuard {
            control: Arc::clone(self),
        }
    }

    fn resume(&self) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.pause_requested = false;
        self.cvar.notify_all();
    }

    pub fn is_pause_requested(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pause_requested
    }

    pub fn is_reader_paused(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .reader_paused
    }

    pub fn mark_stopped(&self) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.reader_stopped = true;
        st.reader_paused = false;
        self.cvar.notify_all();
        drop(st);
        self.wake_reader();
    }

    /// Called by the reader loop when [`is_pause_requested`] is true. Runs `on_pause`
    /// (e.g. restoring cooked terminal mode) before acknowledging pause, waits until resumed
    /// or stopped, then runs `on_resume` if still running.
    pub fn park_while_paused(&self, on_pause: impl FnOnce(), on_resume: impl FnOnce()) {
        on_pause();
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.reader_paused = true;
        self.cvar.notify_all();
        while st.pause_requested && !st.reader_stopped {
            st = self.cvar.wait(st).unwrap_or_else(|e| e.into_inner());
        }
        st.reader_paused = false;
        let stopped = st.reader_stopped;
        drop(st);
        if !stopped {
            on_resume();
        }
    }
}

#[cfg(unix)]
#[allow(clippy::too_many_arguments)]
fn run_live_reader_loop<FPause, FResume, FPaint>(
    input_fd: libc::c_int,
    wake_read_fd: Option<std::os::fd::OwnedFd>,
    stop_bg: Arc<AtomicBool>,
    pause_bg: Arc<LivePauseControl>,
    draft_bg: Arc<Mutex<LineBuffer>>,
    tx: mpsc::UnboundedSender<LiveInputEvent>,
    keybindings: Keybindings,
    mut on_pause: FPause,
    mut on_resume: FResume,
    mut on_paint: FPaint,
) where
    FPause: FnMut(),
    FResume: FnMut(),
    FPaint: FnMut(&LineBuffer),
{
    use std::os::fd::AsRawFd;
    let mut utf8_buf: Vec<u8> = Vec::with_capacity(4);
    let wake_raw = wake_read_fd.as_ref().map(|fd| fd.as_raw_fd());

    while !stop_bg.load(Ordering::SeqCst) {
        if pause_bg.is_pause_requested() {
            pause_bg.park_while_paused(&mut on_pause, &mut on_resume);
            continue;
        }

        if RESIZED.load(Ordering::SeqCst) {
            let Ok(buf) = draft_bg.lock() else { break };
            on_paint(&buf);
        }

        let mut pfds = [
            libc::pollfd {
                fd: input_fd,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: wake_raw.unwrap_or(-1),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let nfds = if wake_raw.is_some() { 2 } else { 1 };
        let ready = unsafe { libc::poll(pfds.as_mut_ptr(), nfds, 30) };
        if ready <= 0 {
            continue;
        }
        if wake_raw.is_some() && (pfds[1].revents & libc::POLLIN) != 0 {
            let mut drain = [0u8; 32];
            while unsafe {
                libc::read(
                    pfds[1].fd,
                    drain.as_mut_ptr() as *mut libc::c_void,
                    drain.len(),
                )
            } > 0
            {}
            continue;
        }
        if stop_bg.load(Ordering::SeqCst) || pause_bg.is_pause_requested() {
            continue;
        }
        if (pfds[0].revents & libc::POLLIN) == 0 {
            if (pfds[0].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL)) != 0 {
                break;
            }
            continue;
        }

        let mut b: u8 = 0;
        let n = unsafe { libc::read(input_fd, &mut b as *mut u8 as *mut libc::c_void, 1) };
        if n <= 0 {
            break;
        }

        let Ok(mut lb) = draft_bg.lock() else {
            break;
        };

        if lb.pasting {
            if b == 0x1b {
                let seq = read_escape_tail_fd(input_fd);
                if seq == b"[201~" {
                    lb.pasting = false;
                    on_paint(&lb);
                }
                continue;
            }
            if b == b'\r' || b == b'\n' {
                lb.insert('\n');
            } else {
                push_utf8_byte(&mut utf8_buf, b, &mut lb);
            }
            continue;
        }

        match b {
            b'\n' => {
                lb.insert('\n');
                on_paint(&lb);
            }
            0x1f => {
                lb.undo();
                on_paint(&lb);
            }
            0x19 if keybindings.resolve_ctrl_byte(b).is_none() => {
                lb.yank(false);
                on_paint(&lb);
            }
            b'\r' => {
                let line = lb.text();
                lb.clear();
                on_paint(&lb);
                if let Some(ev) = classify_submitted_live_line(&line, false) {
                    let _ = tx.send(ev);
                }
            }
            0x03 => {
                lb.clear();
                on_paint(&lb);
                let _ = tx.send(LiveInputEvent::Stop);
            }
            0x04 => {
                lb.delete();
                on_paint(&lb);
            }
            0x7f | 0x08 => {
                lb.backspace();
                on_paint(&lb);
            }
            b if (0x01..=0x1a).contains(&b) => {
                if let Some(action) = keybindings.resolve_ctrl_byte(b) {
                    match action {
                        ComposerAction::Home => lb.move_home(),
                        ComposerAction::End => lb.move_end(),
                        ComposerAction::Left => lb.move_left(),
                        ComposerAction::Right => lb.move_right(),
                        ComposerAction::KillToStart => lb.kill_to_start(),
                        ComposerAction::KillToEnd => lb.kill_to_end(),
                        ComposerAction::KillPrevWord => lb.kill_prev_word(),
                        ComposerAction::HistoryPrev => lb.history_prev(),
                        ComposerAction::HistoryNext => lb.history_next(),
                        ComposerAction::CopyLast
                        | ComposerAction::EditExternal
                        | ComposerAction::ToggleToolOutput
                        | ComposerAction::ToggleThinking
                        | ComposerAction::CycleThinking => {}
                    }
                    on_paint(&lb);
                }
            }
            0x1b => {
                let seq = read_escape_tail_fd(input_fd);
                match classify_escape_sequence(&seq) {
                    LiveEscapeAction::Stop => {
                        let _ = tx.send(LiveInputEvent::Stop);
                    }
                    LiveEscapeAction::AltEnter => {
                        let line = lb.text();
                        lb.clear();
                        on_paint(&lb);
                        if let Some(ev) = classify_submitted_live_line(&line, true) {
                            let _ = tx.send(ev);
                        }
                    }
                    LiveEscapeAction::AltUp => {
                        let _ = tx.send(LiveInputEvent::RecallQueued);
                    }
                    LiveEscapeAction::PasteStart => {
                        lb.start_paste();
                    }
                    LiveEscapeAction::PasteEnd => lb.pasting = false,
                    action => {
                        lb.edit(action);
                        on_paint(&lb);
                    }
                }
            }
            b if b >= 0x20 => {
                push_utf8_byte(&mut utf8_buf, b, &mut lb);
                on_paint(&lb);
            }
            _ => {}
        }
    }
}

/// Handle to the background live-composer reader thread active during a running turn.
pub struct LiveComposerHandle {
    stop: Arc<AtomicBool>,
    pause: Arc<LivePauseControl>,
    draft: Arc<Mutex<LineBuffer>>,
    join: Option<std::thread::JoinHandle<()>>,
}

impl LiveComposerHandle {
    pub fn pause_control(&self) -> Arc<LivePauseControl> {
        self.pause.clone()
    }

    pub fn stop_and_take_draft(mut self) -> String {
        self.stop.store(true, Ordering::SeqCst);
        self.pause.mark_stopped();
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
        self.draft
            .lock()
            .map(|lb| lb.text())
            .unwrap_or_default()
    }
}

impl Drop for LiveComposerHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        self.pause.mark_stopped();
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

#[cfg(unix)]
fn read_escape_tail() -> Vec<u8> {
    read_escape_tail_fd(libc::STDIN_FILENO)
}

#[cfg(unix)]
fn read_escape_tail_fd(fd: libc::c_int) -> Vec<u8> {
    let mut seq = Vec::with_capacity(8);
    let mut pfd = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    while seq.len() < 12 && unsafe { libc::poll(&mut pfd, 1, 25) } > 0 && (pfd.revents & libc::POLLIN) != 0 {
        let mut b: u8 = 0;
        let n = unsafe { libc::read(fd, &mut b as *mut u8 as *mut libc::c_void, 1) };
        if n <= 0 {
            break;
        }
        seq.push(b);
        // A Meta key ends after one byte. Never eat the next keystroke.
        if seq.len() == 1 && !matches!(b, b'[' | b'O' | 0x1b) {
            break;
        }
        // Stop once a CSI terminator (0x40..=0x7E) arrives after `[` or `O`.
        if (seq.len() >= 2 && matches!(seq[0], b'[' | b'O') || seq.starts_with(b"\x1b[") && seq.len() >= 3) && (0x40..=0x7e).contains(&b) {
            break;
        }
    }
    seq
}

fn push_utf8_byte(buf: &mut Vec<u8>, b: u8, line: &mut LineBuffer) {
    if b < 0x80 {
        buf.clear();
        line.insert(b as char);
        return;
    }
    buf.push(b);
    if let Ok(s) = std::str::from_utf8(buf) {
        for ch in s.chars() {
            line.insert(ch);
        }
        buf.clear();
    } else if buf.len() >= 4 {
        buf.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_buffer_handles_editing_utf8_and_history() {
        let mut lb = LineBuffer::new();
        for ch in "hello world".chars() {
            lb.insert(ch);
        }
        lb.backspace();
        assert_eq!(lb.text(), "hello worl");
        lb.move_left();
        lb.insert('x');
        assert_eq!(lb.text(), "hello worxl");
        lb.kill_prev_word();
        assert_eq!(lb.text(), "hello l");
        lb.move_home();
        lb.delete();
        assert_eq!(lb.text(), "ello l");
        lb.move_end();
        lb.push_history("first cmd");
        lb.push_history("second cmd");
        lb.history_prev();
        assert_eq!(lb.text(), "second cmd");
        lb.history_prev();
        assert_eq!(lb.text(), "first cmd");
        lb.history_next();
        assert_eq!(lb.text(), "second cmd");
        lb.history_next();
        assert_eq!(lb.text(), "ello l");
    }

    #[test]
    fn only_a_complete_unedited_paste_into_an_empty_editor_gets_a_marker() {
        let dock = Dock {
            rows: 14, cols: 38, theme: Theme::new(false), task_lines: Vec::new(),
            statusline: String::new(), extra_rows: 0, menu_rows: 0,
        };
        let mut input = LineBuffer::new();
        let body = (0..24).map(|i| format!("line{i:02}: {}", "abcdef".repeat(14)))
            .collect::<Vec<_>>().join("\n");
        let mut draft = LineBuffer::new();
        draft.start_paste();
        for ch in body.chars() { draft.insert(ch); }
        draft.pasting = false;
        assert!(dock.window(&draft).clipped);
        let text = format!("[from: peer] {body}");
        input.start_paste();
        for ch in text.chars() { input.insert(ch); }
        assert!(dock.window(&input).clipped);
        input.pasting = false;
        assert_eq!(dock.window(&input).lines[0], "[paste 2244 03a279796180d9763200]");
        input.insert('x');
        assert!(dock.window(&input).clipped);
        input.start_paste();
        for ch in text.chars() { input.insert(ch); }
        input.pasting = false;
        assert!(dock.window(&input).clipped);
    }

    #[test]
    fn undo_is_bounded_and_never_crosses_prompts() {
        let mut input = LineBuffer::new();
        for ch in "one two".chars() { input.insert(ch); }
        input.undo();
        assert_eq!(input.text(), "one");
        input.kill_prev_word();
        input.edit(classify_escape_sequence(b"[45;5u"));
        assert_eq!(input.text(), "one");
        for _ in 0..50 { input.insert(' '); }
        assert_eq!(input.undo.len(), 40);
        input.clear();
        input.undo();
        assert!(input.is_empty());
    }

    #[test]
    fn word_edits_and_yank_rotation_stay_in_the_draft() {
        let mut lb = LineBuffer::new();
        lb.set_text("one two\nthree four");
        lb.edit(classify_escape_sequence(b"[1;5D"));
        lb.edit(classify_escape_sequence(b"d"));
        lb.kill_to_start();
        assert_eq!(lb.text(), "one two\n");
        lb.yank(false);
        assert_eq!(lb.text(), "one two\nthree ");
        lb.edit(classify_escape_sequence(b"y"));
        assert_eq!(lb.text(), "one two\nfour");
        lb.move_left();
        lb.yank(true);
        assert_eq!(lb.text(), "one two\nfour");
        lb.move_home();
        lb.kill_to_start();
        assert_eq!(lb.text(), "one twofour");
    }

    #[test]
    fn shift_enter_tab_completion_and_external_editor_work() {
        assert!(is_shift_enter_sequence(b"[13;2u"));
        assert!(is_shift_enter_sequence(b"[27;2;13~"));
        assert!(!is_shift_enter_sequence(b"[A"));

        let dir = tempfile::tempdir().unwrap();
        fs::create_dir_all(dir.path().join("src/utils")).unwrap();
        fs::write(dir.path().join("src/utils/parser.rs"), "// parser\n").unwrap();
        fs::write(dir.path().join("README.md"), "# readme\n").unwrap();

        // @ fuzzy completion via Tab.
        let mut lb = LineBuffer::new();
        lb.set_text("check @utpars");
        let rem = lb.complete_at_cursor(dir.path());
        assert!(rem.is_empty());
        assert_eq!(lb.text(), "check @src/utils/parser.rs");

        // Plain path completion via Tab.
        lb.set_text("open RE");
        let rem2 = lb.complete_at_cursor(dir.path());
        assert!(rem2.is_empty());
        assert_eq!(lb.text(), "open README.md");

        // @ fuzzy completion via Tab for a path containing spaces round-trips through expand_at_files.
        fs::create_dir_all(dir.path().join("my docs")).unwrap();
        fs::write(dir.path().join("my docs/design spec.md"), "spec content\n").unwrap();
        lb.set_text("review @designspec");
        let rem_sp = lb.complete_at_cursor(dir.path());
        assert!(rem_sp.is_empty());
        assert_eq!(lb.text(), "review @\"my docs/design spec.md\"");
        let (expanded, attached) = crate::context::expand_at_files(dir.path(), &lb.text());
        assert_eq!(attached, vec!["my docs/design spec.md".to_string()]);
        assert!(expanded.contains("spec content"));

        // External editor helper roundtrips edited temp file cleanly.
        let edited = open_in_editor_with_cmd(
            "sh -c 'printf \"edited prompt\\nline 2\\n\" > \"$1\"' sh",
            "initial draft",
        )
        .unwrap();
        assert_eq!(edited, "edited prompt\nline 2");

        // Launch failure must still remove its temporary prompt file.
        let editor_dir = tempfile::tempdir().unwrap();
        let nonexistent_editor = editor_dir.path().join("missing-editor");
        let command = format!("{:?}", nonexistent_editor);
        let error = open_in_editor_in(&command, "secret", editor_dir.path()).unwrap_err();
        assert!(error.to_string().contains("Failed launching editor"));
        assert!(fs::read_dir(editor_dir.path()).unwrap().next().is_none());
    }

    #[test]
    fn live_escape_and_line_classification_match_pi_and_dojo_bus() {
        assert_eq!(classify_escape_sequence(b""), LiveEscapeAction::Stop);
        assert_eq!(classify_escape_sequence(b"\r"), LiveEscapeAction::AltEnter);
        assert_eq!(classify_escape_sequence(b"[13;3u"), LiveEscapeAction::AltEnter);
        assert_eq!(classify_escape_sequence(b"[1;3A"), LiveEscapeAction::AltUp);
        assert_eq!(classify_escape_sequence(b"\x1b[A"), LiveEscapeAction::AltUp);

        assert_eq!(
            classify_submitted_live_line("pivot to tests", false),
            Some(LiveInputEvent::Steer("pivot to tests".into()))
        );
        assert_eq!(
            classify_submitted_live_line("run benchmarks after", true),
            Some(LiveInputEvent::FollowUp("run benchmarks after".into()))
        );
        assert_eq!(
            classify_submitted_live_line("[from: codex] review ready", false),
            Some(LiveInputEvent::BusMessage("[from: codex] review ready".into()))
        );
        assert_eq!(classify_submitted_live_line("   ", false), None);
    }

    #[cfg(unix)]
    #[test]
    fn live_reader_pause_handoff_gives_picker_exclusive_input_and_resumes_cleanly() {
        use crate::question::{
            UserQuestionOutcome, parse_user_question, prompt_user_question_with_io,
        };
        use std::io::BufReader;
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

        let mut pipe_fds = [-1 as libc::c_int; 2];
        assert_eq!(unsafe { libc::pipe(pipe_fds.as_mut_ptr()) }, 0);
        let read_fd = unsafe { OwnedFd::from_raw_fd(pipe_fds[0]) };
        let mut write_file = unsafe { fs::File::from_raw_fd(pipe_fds[1]) };

        let (tx, mut rx) = mpsc::unbounded_channel();
        let stop = Arc::new(AtomicBool::new(false));
        let (pause, wake_read_fd) = LivePauseControl::new_with_wake_pipe();
        let draft = Arc::new(Mutex::new(LineBuffer::new()));

        let stop_bg = stop.clone();
        let pause_bg = pause.clone();
        let draft_bg = draft.clone();
        let reader_raw_fd = read_fd.as_raw_fd();
        let join = std::thread::spawn(move || {
            let _exit = ReaderExitGuard(pause_bg.clone());
            run_live_reader_loop(
                reader_raw_fd,
                wake_read_fd,
                stop_bg,
                pause_bg,
                draft_bg,
                tx,
                Keybindings::default(),
                || {},
                || {},
                |_| {},
            );
        });

        // 1. Before pause, live reader owns the stream and turns lines into Steer events.
        write_file.write_all(b"steer\nbefore\r").unwrap();
        write_file.flush().unwrap();
        let first = rx.blocking_recv().expect("expected steering event before pause");
        assert_eq!(first, LiveInputEvent::Steer("steer\nbefore".into()));

        // 2. Request acknowledged pause; live reader parks before picker touches the fd.
        let guard = pause.request_pause_and_wait();
        assert!(pause.is_reader_paused());

        // Write picker choice immediately after handoff and read it via a dup'd BufReader.
        write_file.write_all(b"2\n").unwrap();
        write_file.flush().unwrap();
        let dup_fd = unsafe { libc::dup(read_fd.as_raw_fd()) };
        assert!(dup_fd >= 0);
        let picker_file = unsafe { fs::File::from_raw_fd(dup_fd) };
        let mut picker_reader = BufReader::new(picker_file);
        let mut picker_out = Vec::new();
        let q = parse_user_question(&serde_json::json!({
            "question": "Which backend?",
            "options": ["SQLite", "JSONL"]
        }))
        .unwrap();
        let outcome = prompt_user_question_with_io(
            &q,
            Theme::new(false),
            &mut picker_reader,
            &mut picker_out,
        );
        assert_eq!(
            outcome,
            UserQuestionOutcome::Selected {
                index: 1,
                label: "JSONL".into()
            }
        );
        // Live reader must NOT have stolen the picker's input as a steering event.
        assert!(rx.try_recv().is_err());

        // 3. Releasing the guard restores live reader ownership.
        drop(guard);
        write_file.write_all(b"steer\x1b[13;2uafter\r").unwrap();
        write_file.flush().unwrap();
        let after = rx.blocking_recv().expect("expected steering event after resume");
        assert_eq!(after, LiveInputEvent::Steer("steer\nafter".into()));

        stop.store(true, Ordering::SeqCst);
        pause.mark_stopped();
        drop(write_file);
        join.join().unwrap();
        drop(read_fd);
    }
}
