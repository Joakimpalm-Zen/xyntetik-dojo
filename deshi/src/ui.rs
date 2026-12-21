use crate::config::{PermissionMode, ThinkingDisplay, ThinkingLevel};
use crate::telemetry::{SessionMetrics, TurnMetrics, estimate_tokens};
use similar::{ChangeTag, TextDiff};
use std::io::{self, Write};
use std::time::Instant;

const SPINNER: &[&str] = &["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];

pub fn stdin_is_tty() -> bool {
    #[cfg(unix)]
    unsafe {
        libc::isatty(libc::STDIN_FILENO) != 0
    }
    #[cfg(not(unix))]
    {
        false
    }
}

pub fn stdout_is_tty() -> bool {
    #[cfg(unix)]
    unsafe {
        libc::isatty(libc::STDOUT_FILENO) != 0
    }
    #[cfg(not(unix))]
    {
        false
    }
}

pub fn terminal_columns() -> usize {
    #[cfg(unix)]
    unsafe {
        let mut ws: libc::winsize = std::mem::zeroed();
        if libc::ioctl(libc::STDOUT_FILENO, libc::TIOCGWINSZ, &mut ws) == 0 && ws.ws_col > 0 {
            return ws.ws_col as usize;
        }
    }
    std::env::var("COLUMNS")
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
        .filter(|&c| c > 0)
        .unwrap_or(80)
}

/// RAII guard that suppresses terminal input echo while the model or tools are running,
/// so stray keypresses, backspaces (`^H`), and arrow keys never bleed into streaming output.
/// Keeps `ISIG` enabled so `Ctrl+C` still cancels generation immediately.
pub struct TerminalEchoGuard {
    #[cfg(unix)]
    saved: Option<libc::termios>,
}

impl TerminalEchoGuard {
    pub fn acquire() -> Self {
        #[cfg(unix)]
        unsafe {
            if libc::isatty(libc::STDIN_FILENO) == 0 {
                return Self { saved: None };
            }
            let mut orig: libc::termios = std::mem::zeroed();
            if libc::tcgetattr(libc::STDIN_FILENO, &mut orig) != 0 {
                return Self { saved: None };
            }
            let mut quiet = orig;
            quiet.c_lflag &= !(libc::ECHO | libc::ECHOE | libc::ECHOK | libc::ECHONL);
            let _ = libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &quiet);
            Self { saved: Some(orig) }
        }
        #[cfg(not(unix))]
        {
            Self {}
        }
    }
}

impl Drop for TerminalEchoGuard {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(orig) = self.saved {
            unsafe {
                let _ = libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &orig);
            }
        }
    }
}

/// Truncates an ANSI-styled single-line string to at most `max_cols` visible characters,
/// preserving escape sequences and resetting styles if truncated.
pub fn truncate_ansi(s: &str, max_cols: usize) -> String {
    if max_cols == 0 {
        return String::new();
    }
    let mut out = String::with_capacity(s.len());
    let mut visible = 0usize;
    let mut in_escape = false;
    let mut saw_escape = false;
    let mut truncated = false;

    for ch in s.chars() {
        if in_escape {
            out.push(ch);
            if ch.is_ascii_alphabetic() {
                in_escape = false;
            }
            continue;
        }
        if ch == '\x1b' {
            in_escape = true;
            saw_escape = true;
            out.push(ch);
            continue;
        }
        let cells = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(1);
        if visible + cells >= max_cols {
            truncated = true;
            break;
        }
        out.push(ch);
        visible += cells;
    }
    if truncated {
        out.push('…');
    }
    if saw_escape {
        out.push_str("\x1b[0m");
    }
    out
}

/// Live phase spinner shown while prefilling, preparing tool arguments, or running slow tools.
pub struct PhaseSpinner {
    theme: Theme,
    tty: bool,
    enabled: bool,
    active: bool,
    label: String,
    started_at: Instant,
    tick: usize,
}

impl PhaseSpinner {
    pub fn new(theme: Theme, enabled: bool) -> Self {
        Self {
            theme,
            tty: enabled && stdout_is_tty(),
            enabled: false,
            active: false,
            label: String::new(),
            started_at: Instant::now(),
            tick: 0,
        }
    }

    /// Starts (or switches to) a named phase and draws frame 0 immediately so there is zero delay.
    pub fn start(&mut self, label: impl Into<String>) {
        if !self.tty {
            return;
        }
        self.label = label.into();
        self.started_at = Instant::now();
        self.tick = 0;
        self.enabled = true;
        self.tick();
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled
    }

    pub fn tick(&mut self) {
        if !self.enabled || !self.tty {
            return;
        }
        self.active = true;
        let secs = self.started_at.elapsed().as_secs_f64();
        let spin = SPINNER[self.tick % SPINNER.len()];
        self.tick = self.tick.wrapping_add(1);
        print!(
            "\r\x1b[2K{} {} {}",
            self.theme.magenta(spin),
            self.theme.cyan(&format!("{}…", self.label)),
            self.theme.dim(&format!("({secs:.1}s)"))
        );
        let _ = io::stdout().flush();
    }

    pub fn stop(&mut self) {
        if self.active {
            self.active = false;
            print!("\r\x1b[2K");
            let _ = io::stdout().flush();
        }
        self.enabled = false;
    }
}

pub fn format_token_count(n: u64) -> String {
    fmt_k(n)
}

#[derive(Clone, Copy, Debug)]
pub struct Theme {
    pub color: bool,
}

impl Theme {
    pub fn new(color: bool) -> Self {
        Self { color }
    }

    pub fn dim(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[2m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn italic_dim(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[2;3m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn bold(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[1m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn cyan(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[36m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn green(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[32m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn yellow(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[33m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn red(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[31m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn blue(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[34m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn dim_blue(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[2;34m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn bold_blue(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[1;34m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn bold_cyan(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[1;36m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn bold_green(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[1;32m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn bold_yellow(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[1;33m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn bold_red(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[1;31m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }

    pub fn magenta(&self, s: &str) -> String {
        if self.color {
            format!("\x1b[35m{s}\x1b[0m")
        } else {
            s.to_string()
        }
    }
}

mod transcript;
pub use transcript::{print_user_prompt, print_tool_call, print_tool_result_preview};
pub(crate) use transcript::print_shell_output;

/// Manages inline encapsulation of a model's streaming thinking/reasoning channel.
pub struct ThinkingRenderer {
    display: ThinkingDisplay,
    theme: Theme,
    active: bool,
    closed: bool,
    started_at: Option<Instant>,
    chars: usize,
    tick: usize,
    last_render: Option<Instant>,
    pub(crate) transient: bool,
}

impl ThinkingRenderer {
    pub fn new(display: ThinkingDisplay, theme: Theme) -> Self {
        Self {
            display,
            theme,
            active: false,
            closed: false,
            started_at: None,
            chars: 0,
            tick: 0,
            last_render: None,
            transient: false,
        }
    }

    pub fn push(&mut self, delta: &str) {
        if delta.is_empty() {
            return;
        }
        if !self.active {
            self.active = true;
            self.started_at = Some(Instant::now());
            if self.display == ThinkingDisplay::Expanded {
                println!("{} {}", self.theme.magenta("┌─"), self.theme.dim("thinking"));
            }
        }
        self.chars += delta.len();

        match self.display {
            ThinkingDisplay::Hidden => {}
            ThinkingDisplay::Expanded => {
                print!("{}", self.theme.italic_dim(delta));
                let _ = io::stdout().flush();
            }
            ThinkingDisplay::Collapsed => {
                let should_draw = self
                    .last_render
                    .map(|t| t.elapsed().as_millis() >= 80)
                    .unwrap_or(true);
                if should_draw {
                    let secs = self
                        .started_at
                        .map(|t| t.elapsed().as_secs_f64())
                        .unwrap_or(0.0);
                    let tok = estimate_tokens(self.chars);
                    let spin = SPINNER[self.tick % SPINNER.len()];
                    self.tick = self.tick.wrapping_add(1);
                    self.last_render = Some(Instant::now());
                    let tail = format!("thinking… ~{tok} tok ({secs:.1}s)");
                    print!(
                        "\r\x1b[2K{} {}",
                        self.theme.magenta(spin),
                        self.theme.italic_dim(&tail)
                    );
                    let _ = io::stdout().flush();
                }
            }
        }
    }

    pub fn close(&mut self) {
        if !self.active || self.closed {
            return;
        }
        self.closed = true;
        let secs = self
            .started_at
            .map(|t| t.elapsed().as_secs_f64())
            .unwrap_or(0.0);
        let tok = estimate_tokens(self.chars);

        match self.display {
            ThinkingDisplay::Hidden => {}
            ThinkingDisplay::Collapsed if self.transient => {
                print!("\r\x1b[2K");
                let _ = io::stdout().flush();
            }
            ThinkingDisplay::Collapsed => {
                let summary = format!("Thought for {secs:.1}s (~{tok} tok)");
                println!(
                    "\r\x1b[2K{} {}",
                    self.theme.magenta("◈"),
                    self.theme.italic_dim(&summary)
                );
            }
            ThinkingDisplay::Expanded => {
                let footer = format!("thought {secs:.1}s (~{tok} tok)");
                println!(
                    "\n{} {}",
                    self.theme.magenta("└─"),
                    self.theme.dim(&footer)
                );
            }
        }
    }

    pub fn chars(&self) -> usize {
        self.chars
    }
}

/// Live token-by-token inline markdown streamer (zero alternate-screen hijack so Dojo
/// scrollback and `dojo read` stay clean, while tokens appear immediately on screen).
pub struct MarkdownStreamer {
    theme: Theme,
    at_line_start: bool,
    prefix_buf: String,
    in_code_block: bool,
    in_fence_header: bool,
    fence_lang: String,
    in_heading: bool,
    in_bold: bool,
    in_inline_code: bool,
    pending_star: bool,
    printed_any: bool,
    ended_with_newline: bool,
}

impl MarkdownStreamer {
    pub fn new(theme: Theme) -> Self {
        Self {
            theme,
            at_line_start: true,
            prefix_buf: String::new(),
            in_code_block: false,
            in_fence_header: false,
            fence_lang: String::new(),
            in_heading: false,
            in_bold: false,
            in_inline_code: false,
            pending_star: false,
            printed_any: false,
            ended_with_newline: true,
        }
    }

    pub fn push(&mut self, delta: &str) {
        if delta.is_empty() {
            return;
        }
        self.printed_any = true;
        if !self.theme.color {
            print!("{delta}");
            self.ended_with_newline = delta.ends_with('\n');
            let _ = io::stdout().flush();
            return;
        }

        for ch in delta.chars() {
            self.push_char(ch);
        }
        let _ = io::stdout().flush();
    }

    fn push_char(&mut self, ch: char) {
        if self.in_fence_header {
            if ch == '\n' {
                self.in_fence_header = false;
                let lang = self.fence_lang.trim().to_string();
                self.fence_lang.clear();
                if !self.in_code_block {
                    self.in_code_block = true;
                    let hdr = if lang.is_empty() {
                        self.theme.dim("┌── code")
                    } else {
                        self.theme.dim(&format!("┌── {lang}"))
                    };
                    println!("{hdr}");
                } else {
                    self.in_code_block = false;
                    println!("{}", self.theme.dim("└──"));
                }
                self.at_line_start = true;
                self.ended_with_newline = true;
            } else {
                self.fence_lang.push(ch);
            }
            return;
        }

        if self.at_line_start {
            if ch == '\n' {
                let buf = std::mem::take(&mut self.prefix_buf);
                if self.in_code_block {
                    println!("{} {}", self.theme.dim("│"), self.theme.cyan(&buf));
                } else {
                    println!("{buf}");
                }
                self.ended_with_newline = true;
                return;
            }

            self.prefix_buf.push(ch);
            let trimmed = self.prefix_buf.trim_start();

            // Check for code fence start/end: ```
            if trimmed == "```" {
                self.prefix_buf.clear();
                self.at_line_start = false;
                self.in_fence_header = true;
                return;
            }
            // Could still become ``` if every non-leading-space char is ` and len < 3
            if !trimmed.is_empty() && trimmed.chars().all(|c| c == '`') && trimmed.len() < 3 {
                return;
            }
            // If inside a code block and didn't match ```, emit code line prefix immediately
            if self.in_code_block {
                let buf = std::mem::take(&mut self.prefix_buf);
                self.at_line_start = false;
                print!("{} \x1b[36m{buf}", self.theme.dim("│"));
                self.ended_with_newline = false;
                return;
            }
            // Delay only the possible marker. A literal "#define" or
            // a comparison at the start of a line must still stream intact.
            let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
            if ((1..=6).contains(&hashes) && hashes == trimmed.len()) || trimmed == ">" {
                return;
            }
            if (1..=6).contains(&hashes) && &trimmed[hashes..] == " " {
                self.prefix_buf.clear();
                self.at_line_start = false;
                self.in_heading = true;
                print!("\x1b[1;36m");
                self.ended_with_newline = false;
                return;
            }
            if trimmed == "> " {
                self.prefix_buf.clear();
                self.at_line_start = false;
                print!("{} ", self.theme.dim("│"));
                self.ended_with_newline = false;
                return;
            }
            // Leading spaces alone: keep buffering up to 3 spaces in case of indented fence
            if trimmed.is_empty() && self.prefix_buf.len() <= 3 {
                return;
            }

            // Flush the buffered prefix and stream this normal line immediately.
            let buf = std::mem::take(&mut self.prefix_buf);
            self.at_line_start = false;
            for bch in buf.chars() {
                self.emit_inline_char(bch);
            }
            return;
        }

        if ch == '\n' {
            if self.pending_star {
                print!("*");
                self.pending_star = false;
            }
            if self.in_code_block || self.in_heading || self.in_bold || self.in_inline_code {
                print!("\x1b[0m");
            }
            self.in_heading = false;
            self.in_bold = false;
            self.in_inline_code = false;
            println!();
            self.at_line_start = true;
            self.ended_with_newline = true;
            return;
        }

        if self.in_code_block || self.in_heading {
            print!("{ch}");
            self.ended_with_newline = false;
            return;
        }

        self.emit_inline_char(ch);
    }

    fn emit_inline_char(&mut self, ch: char) {
        if self.pending_star {
            self.pending_star = false;
            if ch == '*' && !self.in_inline_code {
                self.in_bold = !self.in_bold;
                if self.in_bold {
                    print!("\x1b[1m");
                } else {
                    print!("\x1b[0m");
                }
                self.ended_with_newline = false;
                return;
            } else {
                print!("*");
            }
        }

        if ch == '`' {
            self.in_inline_code = !self.in_inline_code;
            if self.in_inline_code {
                print!("\x1b[36m");
            } else {
                print!("\x1b[0m");
                if self.in_bold {
                    print!("\x1b[1m");
                }
            }
            self.ended_with_newline = false;
            return;
        }

        if ch == '*' && !self.in_inline_code {
            self.pending_star = true;
            return;
        }

        print!("{ch}");
        self.ended_with_newline = false;
    }

    pub fn finish(&mut self) {
        if !self.theme.color {
            if self.printed_any && !self.ended_with_newline {
                println!();
                self.ended_with_newline = true;
            }
            return;
        }
        if self.in_fence_header {
            self.in_fence_header = false;
            let lang = std::mem::take(&mut self.fence_lang);
            if !self.in_code_block {
                self.in_code_block = true;
                let hdr = if lang.trim().is_empty() {
                    self.theme.dim("┌── code")
                } else {
                    self.theme.dim(&format!("┌── {}", lang.trim()))
                };
                println!("{hdr}");
            } else {
                self.in_code_block = false;
                println!("{}", self.theme.dim("└──"));
            }
            self.ended_with_newline = true;
        }
        if !self.prefix_buf.is_empty() {
            let buf = std::mem::take(&mut self.prefix_buf);
            if self.in_code_block {
                print!("{} \x1b[36m{buf}\x1b[0m", self.theme.dim("│"));
            } else {
                for ch in buf.chars() {
                    self.emit_inline_char(ch);
                }
            }
            self.ended_with_newline = false;
        }
        if self.pending_star {
            print!("*");
            self.pending_star = false;
            self.ended_with_newline = false;
        }
        if self.in_heading || self.in_bold || self.in_inline_code || self.in_code_block {
            print!("\x1b[0m");
        }
        self.in_heading = false;
        self.in_bold = false;
        self.in_inline_code = false;
        if self.printed_any && !self.ended_with_newline {
            println!();
            self.ended_with_newline = true;
        }
        if self.in_code_block {
            self.in_code_block = false;
            println!("{}", self.theme.dim("└──"));
        }
        let _ = io::stdout().flush();
    }
}

pub struct BannerInfo<'a> {
    pub model: &'a str,
    pub base_url: &'a str,
    pub is_runner: bool,
    pub ctx_window: u32,
    pub mode: PermissionMode,
    pub think: ThinkingDisplay,
    pub session_id: &'a str,
    pub context_files: &'a [String],
    pub extra_dirs: &'a [std::path::PathBuf],
    pub pinned_tokens: Option<u64>,
    pub dojo_bus: bool,
    pub hooks_count: usize,
    pub mcp_tools: usize,
    pub skills_count: usize,
}

pub fn print_banner(theme: Theme, info: &BannerInfo<'_>) {
    if info.dojo_bus {
        println!("{}", theme.dim("/help  commands    /stats  session details    @  attach a file"));
    } else {
        let backend = if info.is_runner {
            theme.green("Xyntetik Runner")
        } else {
            theme.cyan("OpenAI/vLLM")
        };
        println!(
            "{} {} {}",
            theme.bold_blue("deshi"),
            theme.dim(&format!("v{}", env!("CARGO_PKG_VERSION"))),
            theme.dim(&format!("({backend})"))
        );
        println!(
            "{}",
            theme.dim(&format!(
                "model: {}  ctx: {}  mode: {}  thinking: {}  session: {}",
                info.model,
                info.ctx_window,
                info.mode.as_str(),
                info.think.as_str(),
                info.session_id
            ))
        );
    }

    let mut extras = Vec::new();
    if !info.context_files.is_empty() {
        extras.push(format!("context: {}", info.context_files.join(", ")));
    }
    if let Some(tok) = info.pinned_tokens {
        extras.push(format!("kv-pinned: {tok} tok"));
    }
    if info.hooks_count > 0 {
        extras.push(format!("hooks: {}", info.hooks_count));
    }
    if info.mcp_tools > 0 {
        extras.push(format!("mcp-tools: {}", info.mcp_tools));
    }
    if info.skills_count > 0 {
        extras.push(format!("skills: {}", info.skills_count));
    }
    if !extras.is_empty() {
        println!("{}", theme.dim(&extras.join("  ·  ")));
    }
    if !info.extra_dirs.is_empty() {
        let dirs_str = info
            .extra_dirs
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", ");
        println!("{}", theme.dim(&format!("extra dirs: {dirs_str}")));
    }

    if !info.dojo_bus {
        println!(
            "{}",
            theme.dim(&format!(
                "server: {}  (/help for commands, /stats for telemetry, @file to attach, Ctrl+D to exit)",
                info.base_url
            ))
        );
        println!();
    }
}

// The persistent shell prefixes the captured output with its exit status.
// Keep it in the session and model input, and show it only once on screen.
fn expanded_body<'a>(name: &str, summary: &str, output: &'a str) -> &'a str {
    if name == "bash" && summary.starts_with("exit ") {
        let (line, rest) = output.split_once('\n').unwrap_or((output, ""));
        if line == summary { return rest; }
    }
    output
}

pub fn print_tool_result_expanded(theme: Theme, name: &str, summary: &str, output: &str) {
    let output = expanded_body(name, summary, output);
    const MAX_EXPANDED_LINES: usize = 80;
    let lines: Vec<&str> = output.lines().collect();
    for line in lines.iter().take(MAX_EXPANDED_LINES) {
        println!("    {}", theme.dim(&format!("│ {line}")));
    }
    if lines.len() > MAX_EXPANDED_LINES {
        println!(
            "    {}",
            theme.dim(&format!(
                "│ … ({} more line(s))",
                lines.len() - MAX_EXPANDED_LINES
            ))
        );
    }
}

pub fn render_unified_diff(theme: Theme, path: &str, old: &str, new: &str) -> String {
    let diff = TextDiff::from_lines(old, new);
    let mut out = String::new();
    let mut shown = 0usize;
    const MAX_DIFF_LINES: usize = 60;

    out.push_str(&format!("  {}\n", theme.dim(&format!("--- {path}"))));
    for hunk in diff.unified_diff().context_radius(2).iter_hunks() {
        out.push_str(&format!("  {}\n", theme.cyan(&format!("{}", hunk.header()))));
        for change in hunk.iter_changes() {
            if shown >= MAX_DIFF_LINES {
                out.push_str(&format!("  {}\n", theme.dim("... (diff truncated)")));
                return out;
            }
            let raw = change.value().trim_end_matches('\n');
            let line = match change.tag() {
                ChangeTag::Delete => theme.red(&format!("-{raw}")),
                ChangeTag::Insert => theme.green(&format!("+{raw}")),
                ChangeTag::Equal => theme.dim(&format!(" {raw}")),
            };
            out.push_str(&format!("  {line}\n"));
            shown += 1;
        }
    }
    out
}

pub(crate) fn turn_warnings(t: &TurnMetrics) -> String {
    let mut warns = Vec::new();
    if t.paging_detected {
        warns.push("paging!");
    }
    if t.reasoning_forced_close {
        warns.push("reasoning-budget-closed");
    }
    if t.loop_guard_interventions > 0 {
        warns.push("loop-guard");
    }
    if t.closure_synthesized {
        warns.push("closure-synthesized");
    }
    if t.repeated_tool_calls {
        warns.push("repeated-tool-call");
    }
    match t.prompt_reuse.as_deref() {
        Some("mismatch") => warns.push("kv-prefix-mismatch"),
        Some("recurrent_reset") => warns.push("recurrent-reset"),
        Some("rope_set") => warns.push("rope-reset"),
        _ => {}
    }

    warns.join(", ")
}

pub fn format_turn_footer(
    theme: Theme,
    t: &TurnMetrics,
    ctx_window: u32,
    soft_ctx: u32,
) -> String {
    format_turn_footer_with_width(theme, t, ctx_window, soft_ctx, terminal_columns())
}

pub fn format_turn_footer_with_width(
    theme: Theme,
    t: &TurnMetrics,
    ctx_window: u32,
    soft_ctx: u32,
    max_cols: usize,
) -> String {
    let mut parts = Vec::new();
    parts.push(format!("{:.1} tok/s", t.decode_tok_s));
    if t.prefill_tok_s > 0.0 {
        parts.push(format!("prefill {:.0} tok/s", t.prefill_tok_s));
    }
    if t.prompt_tokens > 0 {
        let reuse = t
            .prompt_reuse
            .as_deref()
            .filter(|s| *s != "none")
            .map(|s| format!(" · {s}"))
            .unwrap_or_default();
        let win = ctx_window.max(1);
        let pct = (t.prompt_tokens as f64 / win as f64) * 100.0;
        let cap_label = if soft_ctx < ((ctx_window as f64) * 0.80) as u32 {
            format!(
                "{}/{} [soft {}]",
                fmt_k(t.prompt_tokens),
                fmt_k(ctx_window as u64),
                fmt_k(soft_ctx as u64)
            )
        } else {
            format!("{}/{}", fmt_k(t.prompt_tokens), fmt_k(ctx_window as u64))
        };
        parts.push(format!(
            "ctx {cap_label} ({pct:.0}%, {:.0}% cached{reuse})",
            t.cache_hit_pct()
        ));
    }
    if t.reasoning_tokens > 0 {
        parts.push(format!(
            "thought {} / out {} tok",
            t.reasoning_tokens,
            t.visible_tokens()
        ));
    } else if t.completion_tokens > 0 {
        parts.push(format!("out {} tok", t.completion_tokens));
    }
    if let Some(ttft) = t.first_visible_seconds {
        parts.push(format!("ttft {:.2}s", ttft));
    }
    if t.wait_seconds >= 0.2 {
        parts.push(format!("wait {:.1}s", t.wait_seconds));
    }

    let stats_plain = parts.join(" · ");

    let warnings = turn_warnings(t);
    let warn_plain = if warnings.is_empty() { String::new() } else { format!(" [{warnings}]") };
    let content_width = stats_plain.chars().count() + warn_plain.chars().count();

    let mut inner_styled = theme.dim(&stats_plain);
    if !warn_plain.is_empty() {
        inner_styled.push_str(&theme.yellow(&warn_plain));
    }

    // Box geometry: `│ ` (2) + inner_w + ` │` (2) = inner_w + 4 total columns.
    // Top border:   `╭─ stats ` (9) + dashes + `╮` (1) = inner_w + 4 -> dashes = inner_w - 6.
    let max_inner = max_cols.saturating_sub(5).max(12);
    let inner_w = content_width.min(max_inner).max(12);
    let body = if content_width > inner_w {
        truncate_ansi(&inner_styled, inner_w)
    } else {
        format!("{inner_styled}{}", " ".repeat(inner_w - content_width))
    };

    let top_dashes = "─".repeat(inner_w.saturating_sub(6));
    let bot_dashes = "─".repeat(inner_w + 2);
    let top = theme.dim(&format!("╭─ stats {top_dashes}╮"));
    let mid = format!("{} {body} {}", theme.dim("│"), theme.dim("│"));
    let bot = theme.dim(&format!("╰{bot_dashes}╯"));
    format!("{top}\n{mid}\n{bot}")
}

pub struct StatusLineInfo<'a> {
    pub model: &'a str,
    pub ctx_tokens: u64,
    pub soft_ctx: u32,
    pub ctx_window: u32,
    pub avg_decode_tok_s: f64,
    pub cache_hit_pct: f64,
    pub total_tokens: u64,
    pub thinking_tokens: u64,
    pub mode: PermissionMode,
    pub think: ThinkingDisplay,
    pub thinking_level: Option<ThinkingLevel>,
    pub pinned: bool,
    pub mcp_active: usize,
}

/// Standalone terminals show the model name and usage in the status line.
pub fn format_statusline(theme: Theme, info: &StatusLineInfo<'_>) -> String {
    format_statusline_for(theme, info, false)
}

pub(crate) fn format_statusline_for(theme: Theme, info: &StatusLineInfo<'_>, in_pane: bool) -> String {
    let width = if stdout_is_tty() { terminal_columns() } else { usize::MAX };
    status_at_width(theme, info, in_pane, width)
}

fn status_at_width(theme: Theme, info: &StatusLineInfo<'_>, in_pane: bool, width: usize) -> String {
    use unicode_width::UnicodeWidthStr;
    let win = info.ctx_window.max(1) as f64;
    let pct = (info.ctx_tokens as f64 / win) * 100.0;
    let ctx_raw = if info.soft_ctx < ((info.ctx_window as f64) * 0.80) as u32 {
        format!(
            "ctx {}/{} ({:.0}%, soft {})",
            fmt_k(info.ctx_tokens),
            fmt_k(info.ctx_window as u64),
            pct,
            fmt_k(info.soft_ctx as u64)
        )
    } else {
        format!(
            "ctx {}/{} ({:.0}%)",
            fmt_k(info.ctx_tokens),
            fmt_k(info.ctx_window as u64),
            pct
        )
    };
    let ctx_colored = if pct >= 85.0 {
        theme.bold_red(&ctx_raw)
    } else if pct >= 65.0 {
        theme.yellow(&ctx_raw)
    } else {
        theme.dim(&ctx_raw)
    };

    let mode_label = format!("mode:{}", info.mode.as_str());
    let mode_colored = match info.mode {
        PermissionMode::Plan => theme.blue(&mode_label),
        PermissionMode::Manual => theme.yellow(&mode_label),
        PermissionMode::AcceptEdits | PermissionMode::AutoReview => theme.cyan(&mode_label),
        PermissionMode::Auto => theme.green(&mode_label),
    };
    // The pane header already identifies the model. Put permissions and
    // context first so they survive a narrow split. Full usage is in /stats.
    let mut room = width.saturating_sub(2 + mode_label.len() + 3 + ctx_raw.len());
    let mut segs = Vec::new();
    if !in_pane {
        // The agent adds "Deshi · " ahead of this line. Reserve space for
        // permissions and context before assigning columns to the model.
        room = room.saturating_sub(8 + 3);
        if room >= 6 {
            let model = if info.model.width() > room {
                truncate_ansi(info.model, room)
            } else {
                info.model.to_string()
            };
            room -= model.width().min(room);
            segs.push(theme.bold_cyan(&model));
        }
    }
    segs.extend([mode_colored, ctx_colored]);
    let mut optional = |label: &str, styled: String| {
        let needed = 3 + label.width();
        if needed <= room {
            room -= needed;
            segs.push(styled);
        }
    };
    if info.avg_decode_tok_s > 0.0 {
        let label = format!("{:.1} tok/s", info.avg_decode_tok_s);
        optional(&label, theme.dim(&label));
    }
    if let Some(level) = info.thinking_level {
        let label = format!("thinking:{}", level.as_str());
        let colored = match level {
            ThinkingLevel::Off | ThinkingLevel::Minimal => theme.dim(&label),
            ThinkingLevel::Low | ThinkingLevel::Medium => theme.cyan(&label),
            ThinkingLevel::High | ThinkingLevel::Xhigh | ThinkingLevel::Max => theme.yellow(&label),
        };
        optional(&label, colored);
    }
    if !in_pane || info.think != ThinkingDisplay::Collapsed {
        let label = format!("think:{}", info.think.as_str());
        optional(&label, theme.dim(&label));
    }
    if info.pinned {
        optional("kv-pin", theme.green("kv-pin"));
    }
    if info.mcp_active > 0 {
        let label = format!("mcp:{}", info.mcp_active);
        optional(&label, theme.dim(&label));
    }
    if !in_pane && info.total_tokens > 0 {
        let label = format!("{} tok ({} think · {:.0}% cached)",
            fmt_k(info.total_tokens), fmt_k(info.thinking_tokens), info.cache_hit_pct);
        optional(&label, theme.dim(&label));
    }
    segs.join(&theme.dim(" · "))
}

fn fmt_k(n: u64) -> String {
    if n >= 10_000 {
        format!("{:.1}k", n as f64 / 1000.0)
    } else if n >= 1_000 {
        format!("{:.2}k", n as f64 / 1000.0)
    } else {
        n.to_string()
    }
}

pub fn format_session_summary(
    theme: Theme,
    model: &str,
    session_id: &str,
    m: &SessionMetrics,
    ctx_window: u32,
) -> String {
    let mut s = String::new();
    s.push('\n');
    s.push_str(&format!(
        "{}\n",
        theme.bold("── Session Summary ─────────────────────────────────────────────")
    ));
    s.push_str(&format!(
        "  model:     {}  {}\n",
        theme.cyan(model),
        theme.dim(&format!("(session {session_id})"))
    ));
    let turn_word = if m.turns == 1 { "turn" } else { "turns" };
    let tool_word = if m.tool_calls == 1 {
        "tool call"
    } else {
        "tool calls"
    };
    s.push_str(&format!(
        "  activity:  {} {turn_word} · {} {tool_word}\n",
        m.turns, m.tool_calls
    ));

    let prefill_str = if m.avg_prefill_tok_s() > 0.0 {
        format!("  ·  prefill {:.0} tok/s", m.avg_prefill_tok_s())
    } else {
        String::new()
    };
    s.push_str(&format!(
        "  speed:     {}{}\n",
        theme.green(&format!("{:.1} tok/s decode", m.avg_decode_tok_s())),
        theme.dim(&prefill_str)
    ));

    let ctx_pct = (m.last_prompt_tokens as f64 / ctx_window.max(1) as f64) * 100.0;
    s.push_str(&format!(
        "  tokens:    {} total  ({} prompt: {} cached [{:.0}%] + {} eval · {} out: {} thinking + {} visible)\n",
        theme.bold(&m.total_tokens().to_string()),
        m.prompt_tokens,
        m.cached_tokens,
        m.cache_hit_pct(),
        m.eval_tokens,
        m.completion_tokens,
        m.reasoning_tokens,
        m.visible_tokens()
    ));
    s.push_str(&format!(
        "  context:   {}/{} ({:.0}% on last turn)\n",
        m.last_prompt_tokens, ctx_window, ctx_pct
    ));
    let model_s = m.generation_seconds + m.prefill_seconds;
    let total_s = (m.wall_seconds + m.tool_seconds).max(model_s + m.tool_seconds);
    s.push_str(&format!(
        "  time:      {model_s:.1}s model  ·  {:.1}s tools  ·  {total_s:.1}s total\n",
        m.tool_seconds
    ));

    let mut notes = Vec::new();
    if m.spec_drafted > 0 {
        let rate = (m.spec_accepted as f64 / m.spec_drafted as f64) * 100.0;
        notes.push(format!(
            "speculative {}/{} ({:.0}%)",
            m.spec_accepted, m.spec_drafted, rate
        ));
    }
    if m.loop_guard_interventions > 0 {
        notes.push(format!("loop-guard ×{}", m.loop_guard_interventions));
    }
    if m.reasoning_forced_closes > 0 {
        notes.push(format!("reasoning-cap ×{}", m.reasoning_forced_closes));
    }
    if m.closure_events > 0 {
        notes.push(format!("closure-guard ×{}", m.closure_events));
    }
    if !notes.is_empty() {
        s.push_str(&format!("  runner:    {}\n", theme.magenta(&notes.join(" · "))));
    }
    s.push_str(&format!(
        "{}\n",
        theme.dim("────────────────────────────────────────────────────────────────")
    ));
    s
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Approval {
    AllowOnce,
    AllowScope,
    AllowSession,
    Deny,
}

impl Approval {
    /// The answer as Dojo's `PermissionResolved` hook names it.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::AllowOnce => "allow_once",
            Self::AllowScope => "allow_scope",
            Self::AllowSession => "allow_session",
            Self::Deny => "deny",
        }
    }
}

#[derive(Clone, Copy)]
struct PermissionKeys {
    scope: bool,
    session: bool,
}

impl PermissionKeys {
    fn line(self, input: &str) -> Approval {
        match input.trim().to_ascii_lowercase().as_str() {
            "y" | "yes" => Approval::AllowOnce,
            "s" | "scope" if self.scope => Approval::AllowScope,
            "a" | "always" if self.session => Approval::AllowSession,
            _ => Approval::Deny,
        }
    }
}

pub fn prompt_permission(
    theme: Theme,
    tool: &str,
    detail: &str,
    scope_label: Option<&str>,
    closure_warning: bool,
) -> Approval {
    prompt_permission_with(theme, tool, detail, scope_label, closure_warning, None).0
}

/// The terminal prompt, with the desktop asked too when `desk` gives it an offer. The terminal reads keys
/// throughout and decides when it answers first; the desktop can only allow once or deny.
pub fn prompt_permission_with(
    theme: Theme,
    tool: &str,
    detail: &str,
    scope_label: Option<&str>,
    closure_warning: bool,
    desk: Option<(&crate::decide::Desk, crate::decide::Offer)>,
) -> (Approval, crate::decide::AnsweredBy) {
    use crate::decide::AnsweredBy;
    // Bracketed paste on while the terminal prompt is up, so a paste reaches it marked as one.
    // The paused composer has turned it off. It goes on before the prompt is printed, so the
    // prompt and its answer stay one run of text, and off again however the prompt ends.
    #[cfg(unix)]
    struct PasteMarks;
    #[cfg(unix)]
    impl Drop for PasteMarks {
        fn drop(&mut self) {
            print!("\x1b[?2004l");
            let _ = io::stdout().flush();
        }
    }
    #[cfg(unix)]
    let _paste_marks = stdin_is_tty().then(|| {
        print!("\x1b[?2004h");
        PasteMarks
    });
    if closure_warning {
        println!(
            "  {}",
            theme.yellow(
                "⚠ Runner synthesized truncated tool arguments (closure); review carefully!"
            )
        );
    }
    let multiline = detail.contains('\n') && tool.split_whitespace().last() == Some("bash");
    let keys = PermissionKeys {
        scope: scope_label.is_some() && !closure_warning && !multiline,
        session: !multiline,
    };
    let choices = match scope_label {
        _ if multiline => "[y] once / [n] deny:".to_string(),
        Some(sc) if !closure_warning => {
            if let Some(description) = crate::tools::describe_bash_scope(sc) {
                println!("  {}", theme.yellow(&description));
                format!("[y] once / [s] remember scope / [a] always {tool} / [n] deny:")
            } else {
                format!("[y] once / [s] {sc} / [a] always {tool} / [n] deny:")
            }
        }
        _ => "[y/a(lways)/n]:".to_string(),
    };
    print!(
        "  {} {} {} {} ",
        theme.bold_yellow("?"),
        theme.bold_yellow(&format!("Allow {tool}")),
        detail,
        theme.yellow(&choices)
    );
    let _ = io::stdout().flush();

    #[cfg(unix)]
    if stdin_is_tty() {
        return read_permission_key_tty(theme, keys, desk);
    }
    let _ = desk;

    let mut input = String::new();
    if io::stdin().read_line(&mut input).is_err() {
        return (Approval::Deny, AnsweredBy::Terminal);
    }
    let choice = keys.line(&input);
    (choice, AnsweredBy::Terminal)
}

#[cfg(unix)]
fn read_permission_key_tty(
    theme: Theme,
    options: PermissionKeys,
    desk: Option<(&crate::decide::Desk, crate::decide::Offer)>,
) -> (Approval, crate::decide::AnsweredBy) {
    use crate::decide::{AnsweredBy, DeskDecision};
    use std::time::Instant;

    struct RawKeyGuard(libc::termios);
    impl Drop for RawKeyGuard {
        fn drop(&mut self) {
            unsafe {
                let _ = libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &self.0);
            }
        }
    }

    let terminal = |choice| (choice, AnsweredBy::Terminal);
    unsafe {
        // Drop any stale typeahead typed while the model was generating.
        let _ = libc::tcflush(libc::STDIN_FILENO, libc::TCIFLUSH);
        let mut orig: libc::termios = std::mem::zeroed();
        if libc::tcgetattr(libc::STDIN_FILENO, &mut orig) != 0 {
            return terminal(Approval::Deny);
        }
        let mut raw = orig;
        raw.c_lflag &=
            !(libc::ICANON | libc::ECHO | libc::ECHOE | libc::ECHOK | libc::ECHONL | libc::ISIG);
        raw.c_cc[libc::VMIN] = 1;
        raw.c_cc[libc::VTIME] = 0;
        if libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw) != 0 {
            return terminal(Approval::Deny);
        }
        let _guard = RawKeyGuard(orig);

        // The prompt is shown and keys are read: only now is the desktop asked. Its connection ends when this
        // function returns, however it returns.
        let mut pending = desk.and_then(|(desk, offer)| desk.open(offer));
        loop {
            let now = Instant::now();
            if let Some(p) = pending.as_mut() {
                p.expire(now);
            }
            let keys = libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
            let desk_fd = pending.as_ref().and_then(|p| p.poll_fd());
            let mut fds = [keys, desk_fd.unwrap_or(keys)];
            let count = if desk_fd.is_some() { 2 } else { 1 };
            let timeout = pending
                .as_ref()
                .and_then(|p| p.timeout(now))
                .map_or(-1, |t| t.as_millis().min(60_000) as libc::c_int + 1);
            if libc::poll(fds.as_mut_ptr(), count, timeout) < 0 {
                if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                println!("{}", theme.red("no"));
                return terminal(Approval::Deny);
            }
            let (keys, desk_events) = (fds[0].revents, if desk_fd.is_some() { fds[1].revents } else { 0 });
            // The terminal comes first.
            if keys != 0 {
                match read_permission_key(theme, options) {
                    Some(choice) => return terminal(choice),
                    None => continue,
                }
            }
            if desk_events == 0 {
                continue;
            }
            let Some(decision) = pending.as_mut().and_then(|p| p.ready(desk_events, Instant::now())) else {
                continue;
            };
            // A key typed in the same moment still decides.
            let mut key = libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
            while libc::poll(&mut key, 1, 0) > 0 && key.revents != 0 {
                if let Some(choice) = read_permission_key(theme, options) {
                    return terminal(choice);
                }
                key.revents = 0;
            }
            return match decision {
                DeskDecision::AllowOnce => {
                    println!("{}", theme.bold_green("allowed once from Dojo"));
                    (Approval::AllowOnce, AnsweredBy::Desktop)
                }
                DeskDecision::Deny => {
                    println!("{}", theme.bold_red("denied from Dojo"));
                    (Approval::Deny, AnsweredBy::Desktop)
                }
            };
        }
    }
}

/// What the next read of the keyboard found.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum KeyRead {
    Byte(u8),
    /// Nothing arrived within the wait.
    Quiet,
    /// The terminal is gone.
    Closed,
}

/// How long the keyboard must stay quiet after an answer key for the key to count. A person
/// presses one key; text typed or pasted into the prompt arrives as a burst.
const ANSWER_QUIET_MS: i32 = 40;

/// Decides an approval from the keys at the prompt. `next(ms)` reads one byte, waiting at most
/// `ms` milliseconds (`0` when a byte is known to be there). Returns the answer and the word
/// shown after the prompt, or None for a key that answers nothing (an arrow key, Backspace).
///
/// Only a lone answer key approves. A printable key that is not an answer, a paste, or an
/// answer key followed at once by more input is text meant for somewhere else, and denies.
fn decide_permission_key(
    next: &mut dyn FnMut(i32) -> KeyRead,
    options: PermissionKeys,
) -> Option<(Approval, &'static str)> {
    const TYPED: &str = "no (typed text is not an answer)";
    const PASTED: &str = "no (pasted text is not an answer)";
    let b = match next(0) {
        KeyRead::Byte(b) => b,
        KeyRead::Quiet => return None,
        KeyRead::Closed => return Some((Approval::Deny, "no")),
    };
    let answer = match b {
        b'y' | b'Y' => (Approval::AllowOnce, "yes"),
        b's' | b'S' if options.scope => (Approval::AllowScope, "scope"),
        b'a' | b'A' if options.session => (Approval::AllowSession, "always"),
        b'n' | b'N' | b'\r' | b'\n' | 0x03 | 0x04 => return Some((Approval::Deny, "no")),
        0x1b => {
            let first = match next(30) {
                KeyRead::Byte(c) => c,
                // A lone Escape denies.
                KeyRead::Quiet | KeyRead::Closed => return Some((Approval::Deny, "no")),
            };
            if first != b'[' && first != b'O' {
                // Alt with a key: typed, not answered.
                return Some((Approval::Deny, TYPED));
            }
            let mut seq = vec![first];
            loop {
                match next(30) {
                    KeyRead::Byte(c) => {
                        seq.push(c);
                        if (0x40..=0x7e).contains(&c) && (first == b'O' || seq.len() > 1) {
                            break;
                        }
                        if seq.len() > 16 {
                            break;
                        }
                    }
                    KeyRead::Quiet | KeyRead::Closed => break,
                }
            }
            if seq == b"[200~" {
                // Read the paste through to its end so none of it is left as keys. Only the
                // last six bytes are kept, to see the end mark.
                let mut tail = [0u8; 6];
                while &tail != b"\x1b[201~" {
                    match next(200) {
                        KeyRead::Byte(c) => {
                            tail.rotate_left(1);
                            tail[5] = c;
                        }
                        KeyRead::Quiet | KeyRead::Closed => break,
                    }
                }
                return Some((Approval::Deny, PASTED));
            }
            // Arrow keys and other sequences answer nothing.
            return None;
        }
        // Backspace and other control keys answer nothing.
        b if b < 0x20 || b == 0x7f => return None,
        _ => return Some((Approval::Deny, TYPED)),
    };
    match next(ANSWER_QUIET_MS) {
        KeyRead::Byte(_) => Some((Approval::Deny, TYPED)),
        KeyRead::Quiet | KeyRead::Closed => Some(answer),
    }
}

/// Reads one key once stdin has one. The answer it gives, or None for a key that answers nothing.
/// After an answer, whatever else is waiting on the keyboard is dropped, so it is neither read
/// as a later answer nor sent on to the model.
#[cfg(unix)]
fn read_permission_key(theme: Theme, options: PermissionKeys) -> Option<Approval> {
    let mut next = |ms: i32| -> KeyRead {
        unsafe {
            let mut pfd = libc::pollfd {
                fd: libc::STDIN_FILENO,
                events: libc::POLLIN,
                revents: 0,
            };
            if ms > 0 && !(libc::poll(&mut pfd, 1, ms) > 0 && pfd.revents != 0) {
                return KeyRead::Quiet;
            }
            let mut b: u8 = 0;
            match libc::read(
                libc::STDIN_FILENO,
                &mut b as *mut u8 as *mut libc::c_void,
                1,
            ) {
                1 => KeyRead::Byte(b),
                _ => KeyRead::Closed,
            }
        }
    };
    let (choice, word) = decide_permission_key(&mut next, options)?;
    unsafe {
        let _ = libc::tcflush(libc::STDIN_FILENO, libc::TCIFLUSH);
    }
    if choice == Approval::Deny {
        println!("{}", theme.bold_red(word));
    } else {
        println!("{}", theme.bold_green(word));
    }
    Some(choice)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Runs the decider over scripted reads; past the script the keyboard is quiet.
    /// Returns the decision and how many reads it made.
    fn decide(script: &[KeyRead], allow_scope: bool) -> (Option<(Approval, &'static str)>, usize) {
        let mut reads = 0;
        let decision = {
            let mut next = |_ms: i32| {
                let read = script.get(reads).copied().unwrap_or(KeyRead::Quiet);
                reads += 1;
                read
            };
            decide_permission_key(&mut next, PermissionKeys { scope: allow_scope, session: true })
        };
        (decision, reads)
    }

    fn typed(text: &[u8]) -> Vec<KeyRead> {
        text.iter().map(|&b| KeyRead::Byte(b)).collect()
    }

    #[test]
    fn once_only_denies_persistent_answers_on_both_input_paths() {
        let keys = PermissionKeys { scope: false, session: false };
        for key in ["s", "scope", "a", "always"] {
            assert_eq!(keys.line(key), Approval::Deny);
            let mut input = typed(key.as_bytes()).into_iter();
            let result = decide_permission_key(&mut |_| input.next().unwrap_or(KeyRead::Quiet), keys);
            assert_eq!(result.unwrap().0, Approval::Deny);
        }
        assert_eq!(keys.line("yes"), Approval::AllowOnce);
    }

    #[test]
    fn a_lone_answer_key_decides_the_permission_prompt() {
        let lone = |b: u8, scope: bool| decide(&[KeyRead::Byte(b)], scope).0;
        assert_eq!(lone(b'y', false), Some((Approval::AllowOnce, "yes")));
        assert_eq!(lone(b'Y', false), Some((Approval::AllowOnce, "yes")));
        assert_eq!(lone(b'a', false), Some((Approval::AllowSession, "always")));
        assert_eq!(lone(b's', true), Some((Approval::AllowScope, "scope")));
        for deny in [b'n', b'N', b'\r', b'\n', 0x03, 0x04] {
            assert_eq!(lone(deny, true), Some((Approval::Deny, "no")), "{deny:#x}");
        }
        assert_eq!(
            decide(&[KeyRead::Closed], true).0,
            Some((Approval::Deny, "no"))
        );
        assert_eq!(decide(&[KeyRead::Quiet], true).0, None);
    }

    #[test]
    fn typed_text_at_the_permission_prompt_denies_instead_of_approving() {
        let typed_no = Some((Approval::Deny, "no (typed text is not an answer)"));
        // The first key of a sentence decides, so its later 'a' never reaches the prompt.
        assert_eq!(
            decide(&typed(b"please run the listing\r"), true),
            (typed_no, 1)
        );
        // An answer key with more text right behind it is typeahead, not an answer.
        assert_eq!(decide(&typed(b"also check"), true).0, typed_no);
        assert_eq!(decide(&typed(b"yes"), true).0, typed_no);
        assert_eq!(decide(&typed(b"scope"), true).0, typed_no);
        // Scope is no answer where the prompt offers none.
        assert_eq!(decide(&typed(b"s"), false).0, typed_no);
        // Typed letters outside ASCII and Alt with a key are typing too.
        assert_eq!(decide(&typed("\u{e5}".as_bytes()), true).0, typed_no);
        assert_eq!(decide(&typed(b"\x1ba"), true).0, typed_no);
    }

    #[test]
    fn a_paste_at_the_permission_prompt_denies_and_is_read_to_its_end() {
        let paste = typed(b"\x1b[200~y\nalways\x1b[201~");
        let (decision, reads) = decide(&paste, true);
        assert_eq!(
            decision,
            Some((Approval::Deny, "no (pasted text is not an answer)"))
        );
        assert_eq!(
            reads,
            paste.len(),
            "the paste is consumed, none of it left as keys"
        );
        for start in [&b"a"[..], b"y", b"s"] {
            let mut paste = typed(b"\x1b[200~");
            paste.extend(typed(start));
            paste.extend(typed(b"\x1b[201~"));
            assert_eq!(
                decide(&paste, true).0,
                Some((Approval::Deny, "no (pasted text is not an answer)")),
                "a paste of {:?} alone",
                String::from_utf8_lossy(start)
            );
        }
        // Without paste marks a paste is a burst, and a burst never approves.
        for burst in [&b"always"[..], b"a\n", b"y\r", b"sy"] {
            assert_eq!(
                decide(&typed(burst), true).0,
                Some((Approval::Deny, "no (typed text is not an answer)")),
                "{:?}",
                String::from_utf8_lossy(burst)
            );
        }
        // A long paste is read to its end mark.
        let mut long = typed(b"\x1b[200~");
        long.extend(std::iter::repeat_n(KeyRead::Byte(b'a'), 100_000));
        long.extend(typed(b"\x1b[201~"));
        long.push(KeyRead::Byte(b'y'));
        let (decision, reads) = decide(&long, true);
        assert_eq!(
            decision,
            Some((Approval::Deny, "no (pasted text is not an answer)"))
        );
        assert_eq!(reads, long.len() - 1, "stops at the end mark");
    }

    #[test]
    fn keys_that_answer_nothing_leave_the_permission_prompt_open() {
        assert_eq!(decide(&typed(b"\x1b[A"), true).0, None);
        assert_eq!(decide(&typed(b"\x1bOB"), true).0, None);
        assert_eq!(decide(&typed(b"\x1b[1;5D"), true).0, None);
        assert_eq!(decide(&[KeyRead::Byte(0x7f)], true).0, None);
        assert_eq!(decide(&[KeyRead::Byte(0x08)], true).0, None);
        // A lone Escape denies.
        assert_eq!(
            decide(&[KeyRead::Byte(0x1b)], true).0,
            Some((Approval::Deny, "no"))
        );
    }

    #[test]
    fn expanded_shell_output_skips_only_one_matching_status_line() {
        let captured = "exit 0\nexit 0\nhello";
        assert_eq!(expanded_body("bash", "exit 0", captured), "exit 0\nhello");
        assert_eq!(expanded_body("bash", "exit 1", captured), captured);
        assert_eq!(expanded_body("read", "exit 0", captured), captured);
        assert_eq!(expanded_body("bash", "exit 0", "exit 0"), "");
        assert_eq!(expanded_body("bash", "exit 0", "hello"), "hello");
    }

    #[test]
    fn truncate_ansi_preserves_escapes_and_limits_visible_width() {
        let styled = "\x1b[36mn1-128.gguf\x1b[0m · \x1b[2mctx 3.84k/41.0k\x1b[0m";
        let short = truncate_ansi(styled, 15);
        assert!(short.contains("\x1b[36m"));
        assert!(short.ends_with("…\x1b[0m"));
        // Strip ANSI escapes and verify visible width <= 15
        let mut vis = 0usize;
        let mut esc = false;
        for ch in short.chars() {
            if esc {
                if ch.is_ascii_alphabetic() {
                    esc = false;
                }
            } else if ch == '\x1b' {
                esc = true;
            } else {
                vis += 1;
            }
        }
        assert_eq!(vis, 15);
    }

    #[test]
    fn turn_footer_renders_aligned_stats_box() {
        let m = TurnMetrics {
            decode_tok_s: 42.3,
            prefill_tok_s: 235.0,
            prompt_tokens: 3970,
            completion_tokens: 129,
            reasoning_tokens: 56,
            first_visible_seconds: Some(1.42),
            ..Default::default()
        };
        let boxed = format_turn_footer_with_width(Theme::new(false), &m, 167_936, 142_745, 160);
        let lines: Vec<&str> = boxed.lines().collect();
        assert_eq!(lines.len(), 3);
        assert!(lines[0].starts_with("╭─ stats "));
        assert!(lines[0].ends_with('╮'));
        assert!(lines[1].starts_with("│ "));
        assert!(lines[1].ends_with(" │"));
        assert!(lines[2].starts_with('╰'));
        assert!(lines[2].ends_with('╯'));
        let w0 = lines[0].chars().count();
        let w1 = lines[1].chars().count();
        let w2 = lines[2].chars().count();
        assert_eq!(w0, w1);
        assert_eq!(w1, w2);

        // Narrow terminal truncates cleanly while preserving exact right-edge alignment.
        let narrow = format_turn_footer_with_width(Theme::new(false), &m, 167_936, 142_745, 50);
        let nlines: Vec<&str> = narrow.lines().collect();
        assert_eq!(nlines.len(), 3);
        assert!(nlines[1].contains('…'));
        assert_eq!(nlines[0].chars().count(), nlines[1].chars().count());
        assert_eq!(nlines[1].chars().count(), nlines[2].chars().count());
    }
}
