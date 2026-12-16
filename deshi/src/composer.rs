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
    CycleThinking,
    EditExternal(String),
    ToggleToolOutput,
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

    pub fn clear(&mut self) {
        self.chars.clear();
        self.cursor = 0;
        self.history_idx = None;
        self.draft_before_history.clear();
    }

    pub fn set_text(&mut self, text: &str) {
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
        self.history_idx = None;
        self.chars.insert(self.cursor, ch);
        self.cursor += 1;
    }

    pub fn backspace(&mut self) {
        if self.cursor > 0 {
            self.history_idx = None;
            self.cursor -= 1;
            self.chars.remove(self.cursor);
        }
    }

    pub fn delete(&mut self) {
        if self.cursor < self.chars.len() {
            self.history_idx = None;
            self.chars.remove(self.cursor);
        }
    }

    pub fn move_left(&mut self) {
        if self.cursor > 0 {
            self.cursor -= 1;
        }
    }

    pub fn move_right(&mut self) {
        if self.cursor < self.chars.len() {
            self.cursor += 1;
        }
    }

    pub fn move_home(&mut self) {
        self.cursor = 0;
    }

    pub fn move_end(&mut self) {
        self.cursor = self.chars.len();
    }

    pub fn kill_to_start(&mut self) {
        if self.cursor > 0 {
            self.history_idx = None;
            self.chars.drain(..self.cursor);
            self.cursor = 0;
        }
    }

    pub fn kill_to_end(&mut self) {
        if self.cursor < self.chars.len() {
            self.history_idx = None;
            self.chars.truncate(self.cursor);
        }
    }

    pub fn kill_prev_word(&mut self) {
        if self.cursor == 0 {
            return;
        }
        self.history_idx = None;
        let mut idx = self.cursor;
        while idx > 0 && self.chars[idx - 1].is_whitespace() {
            idx -= 1;
        }
        while idx > 0 && !self.chars[idx - 1].is_whitespace() {
            idx -= 1;
        }
        self.chars.drain(idx..self.cursor);
        self.cursor = idx;
    }

    pub fn history_prev(&mut self) {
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
        self.history_idx = Some(next);
        self.chars = self.history[next].chars().collect();
        self.cursor = self.chars.len();
    }

    pub fn history_next(&mut self) {
        let Some(idx) = self.history_idx else {
            return;
        };
        if idx + 1 < self.history.len() {
            let next = idx + 1;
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

    /// Returns `(visible_text, cursor_column_offset)` fitting inside `max_width` columns
    /// with horizontal scrolling when input exceeds one row. Newlines display as `↵`.
    pub fn visible_slice(&self, max_width: usize) -> (String, usize) {
        let max_w = max_width.max(4);
        let display: Vec<char> = self
            .chars
            .iter()
            .map(|&c| if c == '\n' || c == '\r' { '↵' } else { c })
            .collect();
        let len = display.len();
        let start = if self.cursor >= max_w {
            self.cursor + 1 - max_w
        } else {
            0
        };
        let end = (start + max_w).min(len);
        let text: String = display[start..end].iter().collect();
        let col = self.cursor.saturating_sub(start);
        (text, col)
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
            let matches = fuzzy_search_files(cwd, query, 12);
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
        if name == ".git" {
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

/// Manages a pinned 4-row Claude-style composer + statusline dock at the bottom of the
/// terminal while all chat output scrolls above it via DECSTBM (`\x1b[1;<H-4>r`).
/// Native terminal scrollback and `dojo read` stay intact (no alternate screen).
pub struct PinnedComposer {
    theme: Theme,
    enabled: bool,
    rows: usize,
    cols: usize,
    statusline: String,
    task_lines: Vec<String>,
    buffer: LineBuffer,
    keybindings: Keybindings,
    cwd: PathBuf,
}

impl PinnedComposer {
    pub fn new(theme: Theme) -> Self {
        Self::new_with_keybindings(theme, Keybindings::default())
    }

    pub fn new_with_keybindings(theme: Theme, keybindings: Keybindings) -> Self {
        let enabled = stdin_is_tty() && stdout_is_tty() && theme.color;
        let (rows, cols) = terminal_size();
        let mut this = Self {
            theme,
            enabled: enabled && rows >= 8,
            rows,
            cols,
            statusline: String::new(),
            task_lines: Vec::new(),
            buffer: LineBuffer::new(),
            keybindings,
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

    pub fn set_keybindings(&mut self, keybindings: Keybindings) {
        self.keybindings = keybindings;
    }

    pub fn set_cwd(&mut self, cwd: PathBuf) {
        self.cwd = cwd;
    }

    pub fn set_prefill(&mut self, text: &str) {
        self.buffer.set_text(text);
    }

    /// Temporarily releases the pinned scroll region while an external full-screen `$EDITOR` runs.
    pub fn suspend_for_external(&self) {
        if self.enabled {
            print!("\x1b[r\x1b[{};1H\n", self.rows);
            let _ = io::stdout().flush();
        }
    }

    /// Re-initializes the pinned scroll region after an external `$EDITOR` exits.
    pub fn resume_after_external(&mut self) {
        if self.enabled {
            let (r, c) = terminal_size();
            self.rows = r;
            self.cols = c;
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
        let theme = self.theme;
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
                let (rows, cols) = terminal_size();
                if rows < 8 {
                    return;
                }
                let input_row = rows.saturating_sub(1);
                let max_text = cols.saturating_sub(3);
                let (vis, _) = buf.visible_slice(max_text);
                let prompt = theme.bold_blue("> ");
                print!("\x1b7\x1b[{input_row};1H\x1b[2K{prompt}{vis}\x1b8");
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

    fn dock_top_row(&self) -> usize {
        self.rows.saturating_sub(3)
    }

    fn input_row(&self) -> usize {
        self.rows.saturating_sub(2)
    }

    fn dock_bottom_row(&self) -> usize {
        self.rows.saturating_sub(1)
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
        self.rows
            .saturating_sub(4 + self.task_panel_rows())
            .max(1)
    }

    /// Updates the compact task checklist rendered immediately above the composer box.
    pub fn update_tasks(&mut self, lines: Vec<String>) {
        let old_rows = self.task_panel_rows();
        self.task_lines = lines;
        if !self.enabled {
            return;
        }
        let new_rows = self.task_panel_rows();
        if new_rows != old_rows && self.rows >= 8 {
            if new_rows > old_rows {
                let extra = new_rows - old_rows;
                let newlines = "\n".repeat(extra);
                print!("{newlines}\x1b[{extra}A\r\x1b7\x1b[1;{}r\x1b8", self.scroll_bottom());
            } else {
                // Clear vacated task rows before expanding the scroll region back down.
                let start_clear = self.dock_top_row().saturating_sub(old_rows);
                let end_clear = self.dock_top_row().saturating_sub(new_rows);
                print!("\x1b7");
                for row in start_clear..end_clear {
                    print!("\x1b[{row};1H\x1b[2K");
                }
                print!("\x1b[1;{}r\x1b8", self.scroll_bottom());
            }
            let _ = io::stdout().flush();
        }
        self.render_dock_idle(false);
    }

    fn init_viewport(&mut self) {
        let (r, c) = terminal_size();
        self.rows = r;
        self.cols = c;
        if self.rows < 8 {
            self.enabled = false;
            return;
        }
        // Make room for the 4-row dock so existing terminal lines scroll up cleanly instead of being overwritten.
        print!("\n\n\n\n\x1b[4A\r\x1b7");
        // Set scroll region to rows 1..H-4; DECSTBM homes cursor, so restore saved chat cursor after.
        print!("\x1b[1;{}r\x1b8", self.scroll_bottom());
        let _ = io::stdout().flush();
        self.render_dock_idle(true);
    }

    /// Re-applies scroll region and redraws the dock if the terminal was resized.
    pub fn sync_resize(&mut self, at_prompt: bool) {
        if !self.enabled {
            return;
        }
        #[cfg(unix)]
        let resized = RESIZED.swap(false, Ordering::SeqCst);
        #[cfg(not(unix))]
        let resized = false;

        let (r, c) = terminal_size();
        if !resized && r == self.rows && c == self.cols {
            return;
        }
        let old_rows = self.rows;
        self.rows = r;
        self.cols = c;
        if self.rows < 8 {
            print!("\x1b[r");
            let _ = io::stdout().flush();
            return;
        }
        // Preserve chat cursor, update DECSTBM scroll region, clamp inside viewport if shrunk, redraw dock.
        if self.rows < old_rows {
            print!("\x1b[1;{}r\x1b[{};1H", self.scroll_bottom(), self.scroll_bottom());
        } else {
            print!("\x1b7\x1b[1;{}r\x1b8", self.scroll_bottom());
        }
        let _ = io::stdout().flush();
        self.render_dock_idle(!at_prompt);
    }

    /// Updates the pinned statusline row in place without disturbing the scrolling chat above.
    pub fn update_status(&mut self, statusline: String, busy: bool) {
        self.statusline = statusline;
        if !self.enabled {
            return;
        }
        self.sync_resize(!busy);
        self.render_dock_idle(busy);
    }

    /// Draws the 4-row bottom dock (top rule, input row, bottom rule, statusline) while
    /// preserving the chat viewport cursor position via DECSC/DECRC (`\x1b7` / `\x1b8`).
    fn render_dock_idle(&self, busy: bool) {
        if !self.enabled || self.rows < 8 {
            return;
        }
        let w = self.cols.saturating_sub(1).max(20);
        let rule = self.theme.dim_blue(&"─".repeat(w));
        let fitted_status = truncate_ansi(&self.statusline, w);
        let input_preview = if busy {
            format!(
                "{} {}",
                self.theme.magenta("●"),
                self.theme.dim("working… (Ctrl+C to cancel)")
            )
        } else {
            let (vis, _) = self.buffer.visible_slice(w.saturating_sub(3));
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
            input_preview,
            self.dock_bottom_row(),
            rule,
            self.status_row(),
            fitted_status,
        );
        let _ = io::stdout().flush();
    }

    /// Redraws only the input line inside the pinned dock and places the cursor at the edit position.
    fn focus_input_row(&self, continuation: bool) {
        let w = self.cols.saturating_sub(1).max(20);
        let (vis, col) = self.buffer.visible_slice(w.saturating_sub(3));
        let prefix = self.theme.blue(if continuation { "…" } else { "❯" });
        let cursor_col = 3 + col;
        print!(
            "\x1b[{};1H\x1b[2K{} {}\x1b[{};{}H",
            self.input_row(),
            prefix,
            vis,
            self.input_row(),
            cursor_col
        );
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

        self.sync_resize(true);
        // Save the chat cursor position, paint the full dock, then move cursor into the input row.
        self.render_dock_idle(false);
        print!("\x1b7\x1b[?2004h");
        self.focus_input_row(continuation);

        let mut orig: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut orig) } != 0 {
            print!("\x1b8");
            let _ = io::stdout().flush();
            return ComposerEvent::Eof;
        }
        let mut raw = orig;
        raw.c_iflag &= !(libc::IXON | libc::ICRNL);
        raw.c_lflag &= !(libc::ICANON | libc::ECHO | libc::ECHOE | libc::ECHOK | libc::ECHONL | libc::ISIG | libc::IEXTEN);
        raw.c_cc[libc::VMIN] = 1;
        raw.c_cc[libc::VTIME] = 0;
        unsafe {
            let _ = libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw);
        }
        let _guard = RawModeGuard(orig);

        let mut in_paste = false;
        let mut utf8_buf: Vec<u8> = Vec::with_capacity(4);

        let result = loop {
            if RESIZED.swap(false, Ordering::SeqCst) {
                // Temporarily restore chat cursor to preserve it across resize, then re-focus input row.
                print!("\x1b8");
                let _ = io::stdout().flush();
                let old_rows = self.rows;
                let (r, c) = terminal_size();
                self.rows = r;
                self.cols = c;
                if self.rows >= 8 {
                    if self.rows < old_rows {
                        print!("\x1b[1;{}r\x1b[{};1H", self.scroll_bottom(), self.scroll_bottom());
                    } else {
                        print!("\x1b7\x1b[1;{}r\x1b8", self.scroll_bottom());
                    }
                    self.render_dock_idle(false);
                }
                print!("\x1b7");
                self.focus_input_row(continuation);
            }

            let mut pfd = libc::pollfd {
                fd: libc::STDIN_FILENO,
                events: libc::POLLIN,
                revents: 0,
            };
            let ready = unsafe { libc::poll(&mut pfd, 1, 100) };
            if ready <= 0 {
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
            if in_paste {
                if b == 0x1b {
                    let seq = read_escape_tail();
                    if seq == b"[201~" {
                        in_paste = false;
                        self.focus_input_row(continuation);
                    }
                    continue;
                }
                if b == b'\r' || b == b'\n' {
                    self.buffer.insert('\n');
                } else {
                    push_utf8_byte(&mut utf8_buf, b, &mut self.buffer);
                }
                self.focus_input_row(continuation);
                continue;
            }

            match b {
                b'\r' | b'\n' => {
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
                    // Tab: complete filesystem path or @fuzzy workspace file mention
                    let candidates = self.buffer.complete_at_cursor(&self.cwd);
                    if !candidates.is_empty() {
                        print!("\x1b8");
                        println!(
                            "{}",
                            self.theme.dim(&format!("  matches: {}", candidates.join("  ")))
                        );
                        print!("\x1b7");
                    }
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
                    if is_shift_enter_sequence(&seq) {
                        self.buffer.insert('\n');
                    } else {
                        match seq.as_slice() {
                            b"[A" | b"OA" => self.buffer.history_prev(),
                            b"[B" | b"OB" => self.buffer.history_next(),
                            b"[D" | b"OD" => self.buffer.move_left(),
                            b"[C" | b"OC" => self.buffer.move_right(),
                            b"[H" | b"OH" | b"[1~" => self.buffer.move_home(),
                            b"[F" | b"OF" | b"[4~" => self.buffer.move_end(),
                            b"[3~" => self.buffer.delete(),
                            b"[Z" => break ComposerEvent::CycleThinking,
                            b"[1;3A" | b"[1;9A" | b"\x1b[A" => break ComposerEvent::RecallQueued,
                            b"[200~" => in_paste = true,
                            b"[201~" => in_paste = false,
                            _ => {}
                        }
                    }
                }
                b if b >= 0x20 => {
                    push_utf8_byte(&mut utf8_buf, b, &mut self.buffer);
                }
                _ => {}
            }
            self.focus_input_row(continuation);
        };

        drop(_guard);
        // Restore chat cursor into the scrolling viewport above the dock.
        print!("\x1b8");
        let _ = io::stdout().flush();
        self.render_dock_idle(false);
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
            print!("\x1b[r\x1b[{};1H\n", self.rows);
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
    let mut in_paste = false;
    let mut utf8_buf: Vec<u8> = Vec::with_capacity(4);
    let wake_raw = wake_read_fd.as_ref().map(|fd| fd.as_raw_fd());

    while !stop_bg.load(Ordering::SeqCst) {
        if pause_bg.is_pause_requested() {
            pause_bg.park_while_paused(&mut on_pause, &mut on_resume);
            continue;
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

        if in_paste {
            if b == 0x1b {
                let seq = read_escape_tail_fd(input_fd);
                if seq == b"[201~" {
                    in_paste = false;
                    on_paint(&lb);
                }
                continue;
            }
            if b == b'\r' || b == b'\n' {
                lb.insert('\n');
            } else {
                push_utf8_byte(&mut utf8_buf, b, &mut lb);
            }
            on_paint(&lb);
            continue;
        }

        match b {
            b'\r' | b'\n' => {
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
                    LiveEscapeAction::Left => {
                        lb.move_left();
                        on_paint(&lb);
                    }
                    LiveEscapeAction::Right => {
                        lb.move_right();
                        on_paint(&lb);
                    }
                    LiveEscapeAction::Home => {
                        lb.move_home();
                        on_paint(&lb);
                    }
                    LiveEscapeAction::End => {
                        lb.move_end();
                        on_paint(&lb);
                    }
                    LiveEscapeAction::Delete => {
                        lb.delete();
                        on_paint(&lb);
                    }
                    LiveEscapeAction::PasteStart => in_paste = true,
                    LiveEscapeAction::PasteEnd => in_paste = false,
                    LiveEscapeAction::HistoryPrev
                    | LiveEscapeAction::HistoryNext
                    | LiveEscapeAction::Ignore => {}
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
        // Alt+Enter (`ESC \r` / `ESC \n`) is a single-byte tail; stop immediately.
        if seq.len() == 1 && (b == b'\r' || b == b'\n') {
            break;
        }
        // Stop once a CSI terminator (0x40..=0x7E) arrives after `[` or `O`.
        if seq.len() >= 2 && (seq[0] == b'[' || seq[0] == b'O') && (0x40..=0x7e).contains(&b) {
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
    fn visible_slice_scrolls_horizontally_with_cursor() {
        let mut lb = LineBuffer::new();
        for ch in "abcdefghij".chars() {
            lb.insert(ch);
        }
        let (vis, col) = lb.visible_slice(5);
        assert_eq!(vis, "ghij");
        assert_eq!(col, 4);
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
        write_file.write_all(b"steer before\n").unwrap();
        write_file.flush().unwrap();
        let first = rx.blocking_recv().expect("expected steering event before pause");
        assert_eq!(first, LiveInputEvent::Steer("steer before".into()));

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
        write_file.write_all(b"steer after\n").unwrap();
        write_file.flush().unwrap();
        let after = rx.blocking_recv().expect("expected steering event after resume");
        assert_eq!(after, LiveInputEvent::Steer("steer after".into()));

        stop.store(true, Ordering::SeqCst);
        pause.mark_stopped();
        drop(write_file);
        join.join().unwrap();
        drop(read_fd);
    }
}
