//! Bounded, deterministic text collection for local learning sources.
//!
//! [`read_local_source`] collects a UTF-8 regular file or a directory tree
//! under a canonical root without following symlinks, hidden entries, or
//! build/vendor directories.

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context};

/// Maximum number of accepted text files collected from a directory input.
const MAX_FILES: usize = 8;
/// Maximum total returned bytes (headers/separators + content) from a directory input.
const MAX_BYTES: usize = 16 * 1024;
/// Per-file cap applied via `Read::take`.
const MAX_FILE_BYTES: usize = 16 * 1024;
/// Prefix checked for NUL bytes to detect binary content.
const BINARY_PREFIX_BYTES: usize = 8 * 1024;
/// Maximum directory recursion depth the walk descends (1 = the root level).
const MAX_DEPTH: usize = 8;
/// Maximum number of entries the directory walk visits (files and directories).
const MAX_ENTRIES: usize = 1024;

/// Directory names never collected, matched by file name.
const SKIP_DIRS: &[&str] = &[
    ".git",
    "node_modules",
    "target",
    "dist",
    "build",
    "out",
    "vendor",
    ".next",
    ".nuxt",
    ".cache",
    "__pycache__",
    ".venv",
    "venv",
];

fn is_hidden(name: &str) -> bool {
    name.starts_with('.')
}

fn is_skip_dir(name: &str) -> bool {
    SKIP_DIRS.contains(&name)
}

fn canonicalize_root(root: &Path) -> anyhow::Result<PathBuf> {
    root.canonicalize().with_context(|| {
        format!("root '{}' cannot be canonicalized", root.display())
    })
}

/// Resolves `path` to an absolute path under `canonical_root`, refusing
/// symlinks at the top level and escaping the root.
fn resolve_path(canonical_root: &Path, path: &Path) -> anyhow::Result<PathBuf> {
    let absolute = canonical_root.join(path);
    // Reject symlinks at the top level of the input itself.
    let meta = fs::symlink_metadata(&absolute)
        .with_context(|| format!("path '{}' does not exist", path.display()))?;
    if meta.file_type().is_symlink() {
        bail!("refusing to read symlinked path '{}'", path.display());
    }
    let canonical = absolute.canonicalize().with_context(|| {
        format!("path '{}' cannot be canonicalized", path.display())
    })?;
    if !canonical.starts_with(canonical_root) {
        bail!(
            "path '{}' escapes the root '{}'",
            canonical.display(),
            canonical_root.display()
        );
    }
    Ok(canonical)
}

/// Reads `path` capped at `cap` bytes and validates it as UTF-8 text.
/// Every read is bounded via `Read::take`.
fn read_capped_text(path: &Path, cap: usize) -> anyhow::Result<String> {
    let mut buf = {
        let file = fs::File::open(path)
            .with_context(|| format!("could not open '{}'", path.display()))?;
        let mut buf = Vec::new();
        file.take(cap as u64 + 1).read_to_end(&mut buf)?;
        buf
    };
    let truncated = buf.len() > cap;
    buf.truncate(cap);
    if buf.is_empty() {
        return Err(anyhow!(
            "'{}' contains no supported text content",
            path.display()
        ));
    }
    let prefix = buf.len().min(BINARY_PREFIX_BYTES);
    if buf[..prefix].contains(&0) {
        return Err(anyhow!("'{}' looks binary", path.display()));
    }
    if let Err(error) = std::str::from_utf8(&buf) {
        if !truncated || error.error_len().is_some() || error.valid_up_to() == 0 {
            return Err(error).with_context(|| format!("'{}' is not valid UTF-8", path.display()));
        }
        buf.truncate(error.valid_up_to());
    }
    String::from_utf8(buf).with_context(|| format!("'{}' is not valid UTF-8", path.display()))
}

/// Collects regular non-symlink files under `dir`, skipping hidden entries
/// and common build/vendor directories, sorted deterministically. Depth is
/// capped at [`MAX_DEPTH`] and total visited entries at [`MAX_ENTRIES`];
/// exceeding either bound is a clear error.
fn collect_files(
    dir: &Path,
    depth: usize,
    visited: &mut usize,
    out: &mut Vec<PathBuf>,
) -> anyhow::Result<()> {
    if depth > MAX_DEPTH {
        bail!(
            "directory hierarchy exceeds the maximum depth of {MAX_DEPTH}"
        );
    }
    let remaining = MAX_ENTRIES - *visited;
    let mut entries: Vec<_> = fs::read_dir(dir)?
        .take(remaining + 1)
        .collect::<Result<Vec<_>, _>>()
        .with_context(|| format!("could not read '{}'", dir.display()))?;
    if entries.len() > remaining {
        bail!("directory contains too many entries (> {MAX_ENTRIES})");
    }
    *visited += entries.len();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let name = entry.file_name();
        let name_str = name.to_string_lossy().into_owned();
        if is_hidden(&name_str) {
            continue;
        }
        let entry_path = entry.path();
        let ft = entry.file_type().with_context(|| {
            format!("could not stat '{}'", entry_path.display())
        })?;
        if ft.is_symlink() {
            continue; // never follow symlinks
        }
        if ft.is_dir() {
            if is_skip_dir(&name_str) {
                continue;
            }
            collect_files(&entry_path, depth + 1, visited, out)?;
        } else if ft.is_file() {
            out.push(entry_path);
        }
    }
    Ok(())
}

/// Reads `root` and `path` (a UTF-8 regular file or a directory under the
/// canonical root) into a single bounded text block.
///
/// - Plain file: returns the file content.
/// - Directory: returns per-file `--- path ---` headers with bounded content
///   (8 files max, 16 KiB total, each read via `Read::take`), skipping hidden
///   entries, build/vendor directories, symlinks, and binary files.
///
/// Errors are clear for missing, non-regular, non-UTF-8, or empty inputs,
/// for escaping canonical paths, and for a directory with no supported text
/// input. No URL or model calls are made.
pub fn read_local_source(root: &Path, path: &Path) -> anyhow::Result<String> {
    let canonical_root = canonicalize_root(root)?;
    let canonical_path = resolve_path(&canonical_root, path)?;
    let meta = fs::metadata(&canonical_path)
        .with_context(|| format!("cannot stat '{}'", canonical_path.display()))?;

    if meta.is_file() {
        return read_capped_text(&canonical_path, MAX_FILE_BYTES);
    }
    if meta.is_dir() {
        let mut files: Vec<PathBuf> = Vec::new();
        let mut visited = 0usize;
        collect_files(&canonical_path, 1, &mut visited, &mut files)?;
        files.sort();
        let mut out = String::new();
        let mut accepted = 0usize;
        for file in &files {
            if accepted >= MAX_FILES {
                break;
            }
            let rel = file
                .strip_prefix(&canonical_path)
                .unwrap_or(file)
                .display()
                .to_string();
            // Charged against the 16 KiB returned text budget.
            let separator = if out.is_empty() || out.ends_with('\n') {
                ""
            } else {
                "\n"
            };
            let header = format!("{separator}--- {rel} ---\n");
            let remaining = MAX_BYTES.saturating_sub(out.len());
            if remaining <= header.len() {
                continue;
            }
            let cap = (remaining - header.len()).min(MAX_FILE_BYTES);
            let content = match read_capped_text(file, cap) {
                Ok(c) => c,
                Err(_) => continue, // skip unsupported entries; valid later files stay reachable
            };
            out.push_str(&header);
            out.push_str(&content);
            accepted += 1;
        }
        if out.is_empty() {
            bail!("no supported text input under '{}'", canonical_path.display());
        }
        Ok(out)
    } else {
        Err(anyhow!(
            "'{}' is not a regular file or directory",
            canonical_path.display()
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn capped_source_preserves_utf8_at_the_byte_limit() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("notes.txt");
        let prefix = "a".repeat(MAX_FILE_BYTES - 1);
        fs::write(&path, format!("{prefix}é\n")).unwrap();
        assert_eq!(
            read_local_source(dir.path(), Path::new("notes.txt")).unwrap(),
            prefix
        );

        fs::write(&path, b"text\xc3").unwrap();
        assert!(read_local_source(dir.path(), &path).is_err());
    }

    #[test]
    fn directory_headers_start_on_separate_lines() {
        let dir = tempdir().unwrap();
        fs::write(dir.path().join("a.txt"), "first").unwrap();
        fs::write(dir.path().join("b.txt"), "second").unwrap();
        assert_eq!(
            read_local_source(dir.path(), dir.path()).unwrap(),
            "--- a.txt ---\nfirst\n--- b.txt ---\nsecond"
        );
    }

    /// The returned text (headers/separators + content) must stay within the
    /// 16 KiB budget, and files must be emitted in sorted order.
    #[test]
    fn directory_text_is_bounded_with_headers_included() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        // Six files, each a large-ish block of text that would exceed 16 KiB
        // if emitted whole.
        for i in 0..6 {
            let content = format!("{i:02}: {}", "a".repeat(2 * 1024));
            fs::write(root.join(format!("file{i:02}.txt")), content).unwrap();
        }

        let out = read_local_source(root, root).unwrap();
        assert!(out.len() <= MAX_BYTES, "output must fit {} bytes (got {})", MAX_BYTES, out.len());
        // Sorted order: file00 before file01, …
        let mut prev = 0usize;
        for i in 0..3 {
            let pos = out.find(&format!("file{i:02}.txt")).unwrap();
            assert!(pos >= prev, "files must be emitted in sorted order");
            prev = pos;
        }
        assert!(out.contains("file00.txt"));
    }

    /// Binary entries ahead of a valid file must not prevent a later valid
    /// file from being accepted.
    #[test]
    fn valid_text_after_earlier_binary_entries_is_accepted() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        fs::write(root.join("a_binary.bin"), b"needle\0binary").unwrap();
        fs::write(root.join("b_text.txt"), "valid text\n").unwrap();

        let out = read_local_source(root, root).unwrap();
        assert!(out.contains("b_text.txt"), "valid later file must be accepted: {out:?}");
        assert!(out.contains("valid text"));
        assert!(!out.contains("needle"));
    }

    /// Directory walk errors clearly when exceeding the recursion-depth bound.
    #[test]
    fn directory_depth_bound_is_enforced() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        let mut deep = root.to_path_buf();
        for i in 0..MAX_DEPTH + 1 {
            deep.push(format!("d{i}"));
        }
        fs::create_dir_all(&deep).unwrap();
        let err = read_local_source(root, root).unwrap_err();
        assert!(
            err.to_string().contains("depth") || err.to_string().contains("exceeds"),
            "expected a depth-bound error, got: {err}"
        );
    }

    /// Directory walk errors clearly when exceeding the entries bound.
    #[test]
    fn directory_entries_bound_is_enforced() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        for i in 0..(MAX_ENTRIES + 1) {
            fs::write(root.join(format!("file{i:04}.txt")), "x\n").unwrap();
        }
        let err = read_local_source(root, root).unwrap_err();
        assert!(
            err.to_string().contains("entries") || err.to_string().contains("too many"),
            "expected an entries-bound error, got: {err}"
        );
    }
}

// ---------------------------------------------------------------------------
// SkillDraft: bounded, validated skill content rendered as fixed frontmatter.
// ---------------------------------------------------------------------------

/// Maximum JSON input size accepted by [`SkillDraft::parse_json`].
const MAX_JSON_BYTES: usize = 16 * 1024;
/// Minimum/maximum accepted name length in Unicode scalar values.
const MAX_NAME_CHARS: usize = 64;
/// Maximum accepted description length in Unicode scalar values (single line).
const MAX_DESCRIPTION_CHARS: usize = 200;
/// Maximum number of steps accepted.
const MAX_STEPS: usize = 12;
/// Maximum accepted step length in Unicode scalar values (single line).
const MAX_STEP_CHARS: usize = 500;

/// A validated skill draft: a name, a description, and numbered steps.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SkillDraft {
    pub name: String,
    pub description: String,
    pub steps: Vec<String>,
}

/// JSON input shape for [`SkillDraft::parse_json`].
#[derive(serde::Deserialize)]
struct SkillDraftJson {
    name: String,
    description: String,
    steps: Vec<String>,
}

/// Characters allowed nowhere in the generated fields: control characters,
/// bidi control characters, and other invisible format characters, so that
/// preview text and frontmatter cannot be spoofed.
fn is_forbidden_char(c: char) -> bool {
    c.is_control() || matches!(
        c,
        '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{200E}' | '\u{200F}'
        | '\u{202A}'..='\u{202E}'
        | '\u{2060}'..='\u{2069}'
        | '\u{FEFF}'
    )
}

fn validate_name(raw: &str) -> anyhow::Result<String> {
    let name = raw.trim();
    if name.is_empty() {
        return Err(anyhow!("name must not be empty"));
    }
    if name.chars().count() > MAX_NAME_CHARS {
        return Err(anyhow!(
            "name must be at most {MAX_NAME_CHARS} characters"
        ));
    }
    if name.chars().any(is_forbidden_char) {
        return Err(anyhow!("name must not contain control or bidi characters"));
    }
    if name.contains('/') || name.contains('\\') || name.contains('.') {
        return Err(anyhow!(
            "name must not contain path separators or dots (path traversal)"
        ));
    }
    let parts: Vec<&str> = name.split('-').collect();
    for part in &parts {
        if part.is_empty() {
            return Err(anyhow!(
                "name must not have leading, trailing, or consecutive hyphens"
            ));
        }
        for c in part.bytes() {
            if !c.is_ascii_lowercase() && !c.is_ascii_digit() {
                return Err(anyhow!(
                    "name must contain only ASCII lowercase letters and digits, \
                     joined by single hyphens"
                ));
            }
        }
    }
    Ok(name.to_string())
}

fn validate_description(raw: &str) -> anyhow::Result<String> {
    let description = raw.trim();
    if description.is_empty() {
        return Err(anyhow!("description must not be empty"));
    }
    if description.chars().count() > MAX_DESCRIPTION_CHARS {
        return Err(anyhow!(
            "description must be at most {MAX_DESCRIPTION_CHARS} characters"
        ));
    }
    if description.contains('\n') || description.contains('\r') {
        return Err(anyhow!("description must be a single line"));
    }
    if description.chars().any(is_forbidden_char) {
        return Err(anyhow!("description must not contain control or bidi characters"));
    }
    Ok(description.to_string())
}

fn validate_steps(raw: &[String]) -> anyhow::Result<Vec<String>> {
    if raw.is_empty() {
        return Err(anyhow!("steps must contain between 1 and {MAX_STEPS} entries"));
    }
    if raw.len() > MAX_STEPS {
        return Err(anyhow!("steps must contain between 1 and {MAX_STEPS} entries"));
    }
    let mut out = Vec::with_capacity(raw.len());
    for (i, step) in raw.iter().enumerate() {
        let step = step.trim();
        if step.is_empty() {
            return Err(anyhow!("step {} must not be empty", i + 1));
        }
        if step.chars().count() > MAX_STEP_CHARS {
            return Err(anyhow!(
                "step {} must be at most {MAX_STEP_CHARS} characters",
                i + 1
            ));
        }
        if step.contains('\n') || step.contains('\r') {
            return Err(anyhow!("step {} must be a single line", i + 1));
        }
        if step.chars().any(is_forbidden_char) {
            return Err(anyhow!(
                "step {} must not contain control or bidi characters",
                i + 1
            ));
        }
        out.push(step.to_string());
    }
    Ok(out)
}

impl SkillDraft {
    /// Parses and validates a JSON-encoded skill draft. JSON input is limited
    /// to [`MAX_JSON_BYTES`] bytes before parsing. All generated fields are
    /// validated so preview and frontmatter cannot be spoofed.
    pub fn parse_json(input: &str) -> anyhow::Result<Self> {
        if input.len() > MAX_JSON_BYTES {
            bail!("skill JSON exceeds the {MAX_JSON_BYTES}-byte limit");
        }
        let parsed: SkillDraftJson = serde_json::from_str(input)
            .with_context(|| "invalid skill JSON")?;
        let name = validate_name(&parsed.name)?;
        let description = validate_description(&parsed.description)?;
        let steps = validate_steps(&parsed.steps)?;
        Ok(Self {
            name,
            description,
            steps,
        })
    }

    /// Renders the skill as fixed frontmatter matching `src/skills.rs`
    /// (`name`/`description`) plus numbered steps.
    pub fn render_markdown(&self) -> String {
        let mut out = String::from("---\n");
        out.push_str(&format!("name: {}\n", self.name));
        out.push_str(&format!("description: {}\n", self.description));
        out.push_str("---\n");
        for (i, step) in self.steps.iter().enumerate() {
            out.push_str(&format!("\n{}. {}\n", i + 1, step));
        }
        out
    }
}

#[cfg(test)]
mod skill_draft_tests {
    use super::*;

    #[test]
    fn valid_json_parses_and_renders_frontmatter_and_numbered_steps() {
        let draft = SkillDraft::parse_json(
            r#"{"name":"my-skill","description":"Do the thing","steps":["one","two"]}"#,
        )
        .unwrap();
        assert_eq!(draft.name, "my-skill");
        assert_eq!(draft.description, "Do the thing");
        assert_eq!(draft.steps, vec!["one", "two"]);
        let md = draft.render_markdown();
        assert!(md.starts_with("---\nname: my-skill\ndescription: Do the thing\n---\n"));
        assert!(md.contains("\n1. one\n"));
        assert!(md.contains("\n2. two\n"));
        // Round-trip through the skills.rs frontmatter parser shape.
        assert!(md.contains("name: my-skill"));
        assert!(md.contains("description: Do the thing"));
    }

    #[test]
    fn path_traversal_names_are_rejected() {
        for name in ["../evil", "a/b", "..", ".", "a\\b", "a.b"] {
            let input = format!(
                r#"{{"name":"{name}","description":"ok","steps":["one"]}}"#
            );
            assert!(
                SkillDraft::parse_json(&input).is_err(),
                "path traversal name '{name}' must be rejected"
            );
        }
    }

    #[test]
    fn multiline_header_injection_is_rejected() {
        // Description with a trailing delimiter/injection attempt.
        let input = r#"{"name":"ok-name","description":"first\n---\nname: evil","steps":["one"]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
        // Name containing a newline.
        let input = r#"{"name":"ok\nname","description":"desc","steps":["one"]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
        // Step containing a newline.
        let input = r#"{"name":"ok-name","description":"desc","steps":["one\ntwo"]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
    }

    #[test]
    fn empty_steps_are_rejected() {
        let input = r#"{"name":"ok-name","description":"desc","steps":[]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
        let input = r#"{"name":"ok-name","description":"desc","steps":["   "]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
        let input = r#"{"name":"ok-name","description":"desc","steps":["one",""]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
    }

    #[test]
    fn invalid_json_is_rejected() {
        assert!(SkillDraft::parse_json("{not valid").is_err());
        assert!(SkillDraft::parse_json("not json at all").is_err());
        assert!(SkillDraft::parse_json("").is_err());
    }

    #[test]
    fn control_and_bidi_characters_are_rejected() {
        // Control character embedded in the description (JSON-escaped).
        let input = r#"{"name":"ok-name","description":"bad\u001bbell","steps":["one"]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
        // Bidi embedding character in a step (JSON-escaped).
        let input = r#"{"name":"ok-name","description":"desc","steps":["bad\u202Estep"]}"#;
        assert!(SkillDraft::parse_json(input).is_err());
    }

    #[test]
    fn oversized_json_input_is_rejected() {
        let mut big = String::from(r#"{"name":"ok-name","description":"","steps":[""]}"#);
        big.push_str(&" ".repeat(MAX_JSON_BYTES));
        assert!(SkillDraft::parse_json(&big).is_err());
    }

    #[test]
    fn write_new_creates_skill_md_under_canonical_root() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("root");
        fs::create_dir(&root).unwrap();
        let draft = SkillDraft {
            name: "my-skill".to_string(),
            description: "Do the thing".to_string(),
            steps: vec!["one".to_string(), "two".to_string()],
        };
        let path = draft.write_new(&root).unwrap();
        let canonical = root.canonicalize().unwrap();
        assert_eq!(
            path,
            canonical
                .join(".dojo")
                .join("skills")
                .join("my-skill")
                .join("SKILL.md")
        );
        let content = fs::read_to_string(&path).unwrap();
        assert_eq!(content, draft.render_markdown());
    }

    #[test]
    fn write_new_never_overwrites_existing_skill_md() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("root");
        fs::create_dir(&root).unwrap();
        let draft = SkillDraft {
            name: "my-skill".to_string(),
            description: "Do the thing".to_string(),
            steps: vec!["one".to_string()],
        };
        let path = draft.write_new(&root).unwrap();
        fs::write(&path, "sentinel-content\n").unwrap();
        let err = draft.write_new(&root).unwrap_err();
        let msg = err.to_string();
        assert!(
            msg.contains("SKILL.md") && msg.contains("refusing to overwrite"),
            "expected refusal-to-overwrite, got: {msg}"
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), "sentinel-content\n");
    }

    #[cfg(unix)]
    #[test]
    fn write_new_refuses_redirected_parent_symlink() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("root");
        let outside = dir.path().join("outside");
        fs::create_dir(&root).unwrap();
        fs::create_dir(&outside).unwrap();
        let dojo_dir = root.join(".dojo");
        fs::create_dir(&dojo_dir).unwrap();
        std::os::unix::fs::symlink(&outside, dojo_dir.join("skills")).unwrap();

        let draft = SkillDraft {
            name: "my-skill".to_string(),
            description: "Do the thing".to_string(),
            steps: vec!["one".to_string()],
        };
        let err = draft.write_new(&root).unwrap_err();
        let msg = err.to_string();
        assert!(
            msg.contains("symlink"),
            "expected symlink refusal, got: {msg}"
        );
        // The redirected outside directory must remain untouched.
        assert!(!outside.join("my-skill").exists());
    }

    #[test]
    fn steps_beyond_limit_are_rejected() {
        let mut steps = String::new();
        for i in 0..13 {
            if i > 0 {
                steps.push(',');
            }
            steps.push_str(&format!(r#""step {i}""#));
        }
        let input = format!(
            r#"{{"name":"ok-name","description":"desc","steps":[{steps}]}}"#
        );
        assert!(SkillDraft::parse_json(&input).is_err());
    }
}

// ---------------------------------------------------------------------------
// SkillDraft::write_new, bounded, never-overwriting skill file writer.
// ---------------------------------------------------------------------------

impl SkillDraft {
    /// Writes `.dojo/skills/<name>/SKILL.md` under the canonical root and
    /// returns the path written.
    ///
    /// Fields are re-validated every time because drafts may be constructed
    /// outside [`SkillDraft::parse_json`]. The destination is created one
    /// component at a time; `.dojo`, `.dojo/skills` and the named skill
    /// directory must exist as directories (never symlinks) or be created
    /// as missing ones. An existing `SKILL.md`, including a symlink, is
    /// never overwritten.
    ///
    /// `Err` when any component is a symlink/non-directory, when the file
    /// already exists (including a symlinked existing file), or when the
    /// write itself fails.
    pub fn write_new(&self, root: &Path) -> anyhow::Result<PathBuf> {
        let name = validate_name(&self.name)?;
        let description = validate_description(&self.description)?;
        let steps = validate_steps(&self.steps)?;
        let draft = SkillDraft {
            name,
            description,
            steps,
        };

        let canonical_root = canonicalize_root(root)?;
        let dojo_dir = canonical_root.join(".dojo");
        let skills_dir = dojo_dir.join("skills");
        let skill_dir = skills_dir.join(&draft.name);
        let skill_md = skill_dir.join("SKILL.md");

        ensure_component_dir(&dojo_dir, ".dojo")?;
        ensure_component_dir(&skills_dir, ".dojo/skills")?;
        ensure_component_dir(
            &skill_dir,
            &format!(".dojo/skills/{}", draft.name),
        )?;

        if fs::symlink_metadata(&skill_md).is_ok() {
            bail!(
                "SKILL.md already exists at '{}'; refusing to overwrite",
                skill_md.display()
            );
        }

        let content = draft.render_markdown();
        let temp = tempfile::NamedTempFile::new_in(&skill_dir)
            .with_context(|| format!("could not create a temporary file in '{}'", skill_dir.display()))?;
        std::io::Write::write_all(&mut &temp, content.as_bytes())
            .with_context(|| format!("could not write skill content to '{}'", skill_dir.display()))?;
        temp.persist_noclobber(&skill_md)
            .map_err(|e| anyhow!("could not persist skill file '{}': {}", skill_md.display(), e))?;

        Ok(skill_md)
    }
}

fn ensure_component_dir(path: &Path, label: &str) -> anyhow::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                bail!("{label} must not be a symlink");
            }
            if !meta.is_dir() {
                bail!("{label} must be a directory");
            }
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir(path).with_context(|| format!("could not create {label}"))
        }
        Err(e) => Err(e).with_context(|| format!("could not stat {label}")),
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Evidence {
    label: String,
    trials: u32,
    passes: u32,
    retained: u32,
    loops: u32,
    seconds: f64,
    uncached: u64,
}

impl Evidence {
    fn summary(&self) -> anyhow::Result<String> {
        if self.trials == 0 || self.passes > self.trials || self.retained > self.passes
            || !self.seconds.is_finite() || self.seconds <= 0.0
        {
            bail!("invalid trial totals");
        }
        Ok(format!(
            "{}: {}/{} passed, {} retained, {} loops, {} s, {} uncached tokens",
            validate_description(&self.label)?, self.passes, self.trials, self.retained,
            self.loops, self.seconds, self.uncached
        ))
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Lesson {
    model: String,
    confidence: String,
    trigger: String,
    procedure: Vec<String>,
    misses: String,
    baseline: Evidence,
    variant: Evidence,
}

/// Review a comparison explicitly. Never include the record in a model request.
pub fn read_lesson(root: &Path, name: &str, model: &str) -> anyhow::Result<(SkillDraft, String)> {
    let name = validate_name(name)?;
    let root = canonicalize_root(root)?;
    let file = resolve_path(&root, &Path::new(".dojo/lessons").join(format!("{name}.json")))?;
    let meta = fs::metadata(&file)?;
    if !meta.is_file() || meta.len() > MAX_FILE_BYTES as u64 {
        bail!("expected a lesson file of at most 16 KiB");
    }
    let lesson: Lesson = serde_json::from_str(&read_capped_text(&file, MAX_FILE_BYTES)?)?;
    if lesson.model != model || !matches!(lesson.confidence.as_str(), "supported" | "replicated") {
        bail!("expected a supported or replicated comparison for the current model");
    }
    let a = lesson.baseline;
    let b = lesson.variant;
    let review = format!(
        "Comparison for {} ({})\n- {}\n+ {}\nMisses: {}",
        validate_description(model)?, lesson.confidence, a.summary()?, b.summary()?,
        validate_description(&lesson.misses)?
    );
    let cheaper = b.seconds <= a.seconds && b.uncached <= a.uncached
        && (b.seconds < a.seconds || b.uncached < a.uncached);
    if b.trials != a.trials || b.label == a.label || b.passes < a.passes || b.retained < a.retained
        || b.loops > a.loops || (a.passes == b.passes && a.retained == b.retained && !cheaper)
        || b.passes == 0
    {
        bail!("no supported gain on equal trials");
    }
    let draft = SkillDraft {
        name,
        description: validate_description(&lesson.trigger)?,
        steps: validate_steps(&lesson.procedure)?,
    };
    Ok((draft, review))
}

#[cfg(test)]
mod lesson_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_a_supported_local_lesson_can_be_reviewed_and_evidence_stays_out_of_the_skill() {
        let home = tempfile::tempdir().unwrap();
        let root = home.path();
        let folder = root.join(".dojo/lessons");
        fs::create_dir_all(&folder).unwrap();
        let path = folder.join("repair.json");
        let mut record = json!({
            "trigger":"Repair a failing build", "procedure":["Inspect the final diagnostic."],
            "model":"fixture","confidence":"supported","misses":"Partial outputs",
            "baseline":{"label":"unchanged", "trials":6,"passes":5,"retained":2,"loops":0,"seconds":100,"uncached":5000},
            "variant":{"label":"candidate", "trials":6,"passes":5,"retained":4,"loops":0,"seconds":105,"uncached":4000}
        });
        fs::write(&path,record.to_string()).unwrap();
        let (draft, review) = read_lesson(root,"repair","fixture").unwrap();
        assert!(review.contains("Partial outputs") && review.contains("4000"));
        assert!(!draft.render_markdown().contains("Partial outputs"));
        assert!(draft.description.contains("Repair a failing build"));
        assert!(!root.join(".dojo/skills").exists());
        assert!(read_lesson(root,"repair","other").is_err());
        assert!(read_lesson(root,"../repair","fixture").is_err());
        record["variant"]["retained"] = json!(2);
        record["variant"]["uncached"] = json!(5000);
        fs::write(&path,record.to_string()).unwrap();
        assert!(read_lesson(root,"repair","fixture").is_err());
        record["confidence"] = json!("inconclusive");
        record["variant"]["passes"] = json!(6);
        fs::write(&path,record.to_string()).unwrap();
        assert!(read_lesson(root,"repair","fixture").is_err());
    }
}
