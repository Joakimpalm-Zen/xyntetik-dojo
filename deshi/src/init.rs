//! Read-only repository exploration and diff-gated `AGENTS.md` generation (`/init`).

use crate::ui::Theme;
use anyhow::{Context, Result, anyhow};
use similar::{ChangeTag, TextDiff};
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::path::Path;

pub const INIT_SYSTEM_PROMPT: &str = "\
You are generating a concise, high-signal AGENTS.md file for a software repository.\n\
You ONLY have read-only tools (glob, outline, read, grep). Do NOT try to edit files.\n\
Explore the repository layout, build/package manifests, test configuration, and CI files, \
then output ONLY the final Markdown content for AGENTS.md covering:\n\
1. Project overview (language, architecture, key entry points)\n\
2. Repository layout (important directories and modules)\n\
3. Build, test, lint, and run commands (exact verified commands from manifests/scripts)\n\
4. Coding conventions, safety rules, and gotchas found in the repo\n\
Keep it crisp (roughly 40-120 lines), concrete, and accurate to what you actually observed. \
Do not wrap the whole output in commentary.";

pub fn build_init_user_prompt(cwd: &Path, existing_agents_md: Option<&str>) -> String {
    let mut prompt = format!(
        "Explore the repository at `{}` using glob, outline, read, and grep, then produce a complete AGENTS.md.",
        cwd.display()
    );
    if let Some(existing) = existing_agents_md {
        let trimmed = existing.trim();
        if !trimmed.is_empty() {
            prompt.push_str(
                "\n\nAn AGENTS.md already exists below. Update and improve it while preserving valid project-specific guidance:\n\n```markdown\n",
            );
            prompt.push_str(trimmed);
            prompt.push_str("\n```");
        }
    }
    prompt
}

/// Normalizes model output into clean `AGENTS.md` markdown, stripping an outer fenced
/// code block if the model wrapped the entire document in one.
pub fn extract_markdown_body(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let unwrapped = if trimmed.starts_with("```") && trimmed.ends_with("```") {
        let mut lines = trimmed.lines();
        let first = lines.next().unwrap_or("");
        let rest: Vec<&str> = lines.collect();
        if first.starts_with("```")
            && rest.last().map(|l| l.trim() == "```").unwrap_or(false)
            && rest.len() >= 1
        {
            rest[..rest.len() - 1].join("\n")
        } else {
            trimmed.to_string()
        }
    } else {
        trimmed.to_string()
    };
    let clean = unwrapped.trim();
    if clean.is_empty() {
        String::new()
    } else {
        format!("{clean}\n")
    }
}

/// Renders a colored unified diff between the existing `AGENTS.md` (if any) and the
/// proposed content so the user can review every line before approving.
pub fn render_agents_md_diff(theme: Theme, existing: Option<&str>, proposed: &str) -> String {
    let old = existing.unwrap_or("");
    let diff = TextDiff::from_lines(old, proposed);
    let mut out = String::new();
    let old_label = if existing.is_some() {
        "--- AGENTS.md (existing)"
    } else {
        "--- /dev/null"
    };
    out.push_str(&format!("{}\n", theme.dim(old_label)));
    out.push_str(&format!("{}\n", theme.dim("+++ AGENTS.md (proposed)")));

    for group in diff.grouped_ops(3) {
        if let (Some(first), Some(last)) = (group.first(), group.last()) {
            let old_start = first.old_range().start + 1;
            let old_len = last.old_range().end - first.old_range().start;
            let new_start = first.new_range().start + 1;
            let new_len = last.new_range().end - first.new_range().start;
            out.push_str(&format!(
                "{}\n",
                theme.cyan(&format!("@@ -{old_start},{old_len} +{new_start},{new_len} @@"))
            ));
        }
        for op in group {
            for change in diff.iter_changes(&op) {
                let line = change.value().trim_end_matches('\n');
                match change.tag() {
                    ChangeTag::Delete => {
                        out.push_str(&format!("{}\n", theme.red(&format!("-{line}"))));
                    }
                    ChangeTag::Insert => {
                        out.push_str(&format!("{}\n", theme.green(&format!("+{line}"))));
                    }
                    ChangeTag::Equal => {
                        out.push_str(&format!("{}\n", theme.dim(&format!(" {line}"))));
                    }
                }
            }
        }
    }
    out
}

pub fn prompt_init_approval(theme: Theme, is_update: bool) -> bool {
    let verb = if is_update { "Update" } else { "Write" };
    print!("{}", theme.cyan(&format!("{verb} AGENTS.md? [y/N]: ")));
    let _ = std::io::stdout().flush();
    let mut line = String::new();
    if std::io::stdin().read_line(&mut line).is_err() {
        return false;
    }
    matches!(line.trim().to_ascii_lowercase().as_str(), "y" | "yes")
}

/// Reads an existing `AGENTS.md` file, distinguishing a missing file (`Ok(None)`) from real
/// read/permission/I/O errors (`Err(...)`).
pub fn read_existing_agents_md(path: &Path) -> Result<Option<String>> {
    match fs::read_to_string(path) {
        Ok(content) => Ok(Some(content)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e).with_context(|| format!("Failed reading existing {}", path.display())),
    }
}

/// Writes `proposed` to `AGENTS.md` only if the file on disk still matches the pre-generation
/// snapshot (`expected_existing`). Uses exclusive creation (`create_new(true)`) for new files so
/// concurrently created files are never silently overwritten.
pub fn write_agents_md_checked(
    path: &Path,
    expected_existing: Option<&str>,
    proposed: &str,
) -> Result<()> {
    match expected_existing {
        None => {
            let mut f = match OpenOptions::new().write(true).create_new(true).open(path) {
                Ok(file) => file,
                Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                    return Err(anyhow!(
                        "{} was created while /init was running; refusing to overwrite unseen changes.",
                        path.display()
                    ));
                }
                Err(e) => {
                    return Err(e).with_context(|| format!("Failed creating {}", path.display()));
                }
            };
            f.write_all(proposed.as_bytes())
                .with_context(|| format!("Failed writing {}", path.display()))?;
            f.flush()
                .with_context(|| format!("Failed flushing {}", path.display()))?;
            Ok(())
        }
        Some(orig) => {
            let current = read_existing_agents_md(path)?;
            if current.as_deref() != Some(orig) {
                return Err(anyhow!(
                    "{} changed on disk while /init was running; refusing to overwrite unseen changes.",
                    path.display()
                ));
            }
            fs::write(path, proposed)
                .with_context(|| format!("Failed updating {}", path.display()))?;
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn extract_markdown_body_unwraps_outer_fence_and_normalizes_newline() {
        assert_eq!(
            extract_markdown_body("```markdown\n# AGENTS.md\n\n- Build: cargo build\n```"),
            "# AGENTS.md\n\n- Build: cargo build\n"
        );
        assert_eq!(extract_markdown_body("# Plain\nBody"), "# Plain\nBody\n");
        assert_eq!(extract_markdown_body("   \n  "), "");
    }

    #[test]
    fn render_agents_md_diff_handles_create_and_update() {
        let theme = Theme::new(false);
        let created = render_agents_md_diff(theme, None, "# AGENTS.md\n- cargo test\n");
        assert!(created.contains("--- /dev/null"));
        assert!(created.contains("+++ AGENTS.md (proposed)"));
        assert!(created.contains("+# AGENTS.md"));
        assert!(created.contains("+- cargo test"));

        let updated = render_agents_md_diff(
            theme,
            Some("# AGENTS.md\n- old cmd\n"),
            "# AGENTS.md\n- cargo test\n",
        );
        assert!(updated.contains("--- AGENTS.md (existing)"));
        assert!(updated.contains("-- old cmd"));
        assert!(updated.contains("+- cargo test"));
    }

    #[test]
    fn checked_write_distinguishes_read_errors_and_guards_concurrent_changes() {
        let dir = tempdir().unwrap();
        let target = dir.path().join("AGENTS.md");

        // Missing file returns Ok(None).
        assert_eq!(read_existing_agents_md(&target).unwrap(), None);

        // Concurrent creation before exclusive write is rejected without overwriting.
        fs::write(&target, "# concurrent creation\n").unwrap();
        let err = write_agents_md_checked(&target, None, "# generated\n").unwrap_err();
        assert!(err.to_string().contains("created while /init was running"));
        assert_eq!(fs::read_to_string(&target).unwrap(), "# concurrent creation\n");

        // Concurrent modification of an existing file is rejected without overwriting.
        let orig = read_existing_agents_md(&target).unwrap();
        fs::write(&target, "# user edited in parallel\n").unwrap();
        let err2 = write_agents_md_checked(&target, orig.as_deref(), "# generated\n").unwrap_err();
        assert!(err2.to_string().contains("changed on disk while /init was running"));
        assert_eq!(
            fs::read_to_string(&target).unwrap(),
            "# user edited in parallel\n"
        );

        // Matching snapshot succeeds.
        let latest = read_existing_agents_md(&target).unwrap();
        write_agents_md_checked(&target, latest.as_deref(), "# generated\n").unwrap();
        assert_eq!(fs::read_to_string(&target).unwrap(), "# generated\n");

        // Unreadable / non-file path (e.g. directory named AGENTS.md) surfaces an error rather
        // than being treated as missing.
        let bad_dir = tempdir().unwrap();
        let bad_target = bad_dir.path().join("AGENTS.md");
        fs::create_dir(&bad_target).unwrap();
        assert!(read_existing_agents_md(&bad_target).is_err());
    }
}
