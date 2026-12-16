use std::fs::File;
use std::io::Read;
use std::path::Path;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};

use crate::lsp_transport::utf16_column;

const MAX_DOCUMENT_BYTES: u64 = 1024 * 1024;

/// An LSP document read from the project root.
#[derive(Debug)]
pub(crate) struct LspDocument {
    pub(crate) uri: String,
    pub(crate) text: String,
    pub(crate) language_id: &'static str,
}

fn language_id_for_extension(extension: &str) -> Result<&'static str> {
    match extension {
        "rs" => Ok("rust"),
        "py" | "pyi" => Ok("python"),
        "c" | "h" => Ok("c"),
        "cc" | "cpp" | "cxx" | "hh" | "hpp" | "hxx" => Ok("cpp"),
        _ => bail!("Unsupported source file extension: {extension}"),
    }
}

impl LspDocument {
    /// Load a project file as an LSP document.
    ///
    /// Joins relative paths to root, canonicalizes root and target, and
    /// rejects paths outside root (including symlink escapes). Only regular
    /// files up to 1 MiB are read; contents must be UTF-8.
    pub(crate) fn load(root: &Path, path: &Path) -> Result<Self> {
        let absolute_root = root.canonicalize().context("Resolving project root")?;
        let target = if path.is_absolute() {
            path.to_path_buf()
        } else {
            absolute_root.join(path)
        };
        let canonical_target = target.canonicalize().context("Resolving source file")?;

        if !canonical_target.starts_with(&absolute_root) {
            bail!("Source file is outside the project root");
        }

        let metadata = std::fs::metadata(&canonical_target).context("Reading file metadata")?;
        if !metadata.is_file() {
            bail!("Source file is not a regular file");
        }

        let extension = canonical_target
            .extension()
            .and_then(|ext| ext.to_str())
            .unwrap_or_default()
            .to_ascii_lowercase();
        let language_id = language_id_for_extension(extension.as_str())?;

        let file = File::open(&canonical_target).context("Opening source file")?;
        let mut bytes = Vec::new();
        file.take(MAX_DOCUMENT_BYTES + 1)
            .read_to_end(&mut bytes)
            .context("Reading source file")?;
        if bytes.len() as u64 > MAX_DOCUMENT_BYTES {
            bail!("Source file exceeds 1 MiB cap");
        }
        let text = String::from_utf8(bytes).context("Source file is not valid UTF-8")?;

        let uri = reqwest::Url::from_file_path(&canonical_target)
            .map_err(|_| anyhow::anyhow!("Computing source file URI"))?
            .to_string();

        Ok(Self {
            uri,
            text,
            language_id,
        })
    }

    /// Convert a one-based (line, column) position to the LSP line/character
    /// JSON form using UTF-16 code units. An empty final line after a trailing
    /// newline is accepted.
    pub(crate) fn position(&self, line: usize, column: usize) -> Result<Value> {
        if line == 0 {
            bail!("Lines start at 1");
        }
        let lines: Vec<&str> = self.text.split('\n').collect();
        let Some(line_text) = lines.get(line - 1) else {
            bail!("Line is past the end of the document");
        };
        let character = utf16_column(line_text, column)?;
        Ok(json!({"line": line - 1, "character": character}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn position_uses_utf16_and_supports_empty_final_line() {
        let root = tempfile::tempdir().unwrap();
        let file = root.path().join("unicode.py");
        std::fs::write(&file, "let ø = 2;\n// next\n").unwrap();
        let doc = LspDocument::load(root.path(), Path::new("unicode.py")).unwrap();

        assert_eq!(doc.language_id, "python");
        assert!(doc.uri.ends_with("/unicode.py"));
        assert_eq!(doc.position(1, 1).unwrap()["character"], 0);
        assert_eq!(doc.position(1, 6).unwrap()["character"], 5);
        assert_eq!(doc.position(2, 1).unwrap()["character"], 0);
        assert_eq!(doc.position(2, 3).unwrap()["character"], 2);
        assert_eq!(doc.position(3, 1).unwrap()["character"], 0);
        assert_eq!(doc.position(3, 1).unwrap()["line"], 2);

        assert!(doc.position(0, 1).is_err());
        assert!(doc.position(4, 1).is_err());
    }

    #[test]
    fn rejects_paths_outside_root() {
        let parent = tempfile::tempdir().unwrap();
        let root = parent.path().join("root");
        let outside = parent.path().join("outside");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("evil.rs"), "fn main() {}").unwrap();

        // Absolute path outside the root.
        let err = LspDocument::load(&root, &outside.join("evil.rs")).unwrap_err();
        assert!(err.to_string().contains("outside"));

        // Relative path traversal.
        let err = LspDocument::load(&root, Path::new("../outside/evil.rs")).unwrap_err();
        assert!(err.to_string().contains("outside"));

        // Symlink escape.
        let link = root.join("escape.rs");
        std::os::unix::fs::symlink(outside.join("evil.rs"), &link).unwrap();
        let err = LspDocument::load(&root, Path::new("escape.rs")).unwrap_err();
        assert!(err.to_string().contains("outside"));
    }
}
