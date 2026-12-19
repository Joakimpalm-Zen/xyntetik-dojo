use super::{Theme, stdout_is_tty};

enum Block {
    Prompt,
    Call,
    Result(bool),
}

impl Block {
    fn style(&self, dojo: bool, light: bool) -> &'static str {
        // Both Dojo shells map bright white backgrounds to their live theme's
        // message band. Keep the foreground relative to the pane palette.
        if dojo {
            return match self {
                Self::Prompt => "107;1",
                Self::Call => "107;36",
                Self::Result(true) => "107;32",
                Self::Result(false) => "107;1;31",
            };
        }
        // In a standalone terminal pair foreground and background so the
        // text is legible even when the terminal's default colours are unknown.
        match (self, light) {
            (Self::Prompt, false) => "1;38;5;195;48;5;24",
            (Self::Call, false) => "38;5;152;48;5;236",
            (Self::Result(true), false) => "38;5;157;48;5;236",
            (Self::Result(false), false) => "38;5;217;48;5;236",
            (Self::Prompt, true) => "1;38;5;24;48;5;153",
            (Self::Call, true) => "38;5;23;48;5;254",
            (Self::Result(true), true) => "38;5;22;48;5;254",
            (Self::Result(false), true) => "38;5;88;48;5;254",
        }
    }

    fn print(&self, text: &str) {
        let light = std::env::var("COLORFGBG")
            .is_ok_and(|s| matches!(s.rsplit(';').next(), Some("7" | "15")));
        let style = self.style(std::env::var_os("DOJO_PANE").is_some(), light);
        // Erase to the edge in the current colour. Padding with spaces would
        // leave those spaces in selections and wrap them on resize.
        for line in text.split('\n') {
            println!("\x1b[{style}m{line}\x1b[K\x1b[0m");
        }
    }
}

fn bands(theme: Theme) -> bool {
    theme.color && stdout_is_tty() && !std::env::var("TERM").is_ok_and(|s| s == "dumb")
}

pub fn print_user_prompt(theme: Theme, prompt: &str) {
    println!();
    for (idx, line) in prompt.lines().enumerate() {
        let prefix = if idx == 0 { "❯ " } else { "  " };
        let row = format!("{prefix}{line}");
        if bands(theme) {
            Block::Prompt.print(&row);
        } else {
            println!("{}", theme.bold_blue(&row));
        }
    }
    if bands(theme) {
        println!();
    }
}

pub fn print_tool_call(theme: Theme, name: &str, summary: &str) {
    if bands(theme) {
        let label = if name == "bash" { "$" } else { name };
        Block::Call.print(&format!(" {label} {summary}"));
    } else {
        println!(
            "{} {} {}",
            theme.cyan("●"),
            theme.bold_cyan(name),
            theme.dim(summary)
        );
    }
}

fn print_tool_line(theme: Theme, line: &str) {
    if bands(theme) {
        Block::Call.print(&format!("   {line}"));
    } else {
        println!("  {}", theme.dim(&format!("│ {line}")));
    }
}

pub fn print_tool_result_preview(theme: Theme, ok: bool, summary: &str) {
    if bands(theme) {
        Block::Result(ok).print(&format!(" {} {summary}", if ok { "✓" } else { "✗" }));
        println!();
    } else {
        let badge = if ok {
            theme.bold_green("✓")
        } else {
            theme.bold_red("✗")
        };
        println!("  {badge} {}", theme.dim(summary));
    }
}

pub(crate) fn print_shell_output(theme: Theme, text: &str, printed: &mut usize) {
    const LIMIT: usize = 40;
    for line in text.lines() {
        if *printed > LIMIT {
            break;
        }
        let shown = if *printed == LIMIT {
            "… (streaming output truncated in view)"
        } else {
            line
        };
        print_tool_line(theme, shown);
        *printed += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::super::{PermissionMode, StatusLineInfo, Theme, ThinkingDisplay, status_at_width};
    use unicode_width::UnicodeWidthStr;

    #[test]
    fn status_reserves_context_and_permissions_even_for_a_long_model() {
        let model = "模型".repeat(45);
        let info = StatusLineInfo {
            model: &model,
            ctx_tokens: 300,
            ctx_window: 8192,
            soft_ctx: 8192,
            avg_decode_tok_s: 30.0,
            cache_hit_pct: 80.0,
            total_tokens: 700,
            thinking_tokens: 100,
            mode: PermissionMode::Manual,
            think: ThinkingDisplay::Collapsed,
            thinking_level: None,
            pinned: false,
            mcp_active: 0,
        };
        for width in [60, 80, 120] {
            let line = status_at_width(Theme::new(false), &info, false, width);
            assert!(line.contains("模型") && line.contains("mode:manual · ctx "));
            assert!(line.width() + "Deshi · ".width() < width);
            assert!(!line.contains("cached"));
        }
    }
}
