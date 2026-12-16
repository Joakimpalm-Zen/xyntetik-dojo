use anyhow::{Context, Result, bail};
use std::ffi::OsString;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use uuid::Uuid;

pub(crate) fn output_directory(session_file: &Path) -> PathBuf {
    let path = std::path::absolute(session_file).unwrap_or_else(|_| session_file.to_path_buf());
    let mut name = OsString::from(path.as_os_str());
    name.push(".outputs");
    PathBuf::from(name)
}

pub(crate) const SESSION_OUTPUT_BYTES: usize = 64 * 1024 * 1024;

pub(crate) struct SpillWriter {
    limit: usize,
    file: BufWriter<File>,
    path: PathBuf,
    bytes: usize,
    newlines: usize,
    ended_with_newline: bool,
    committed: bool,
}

impl SpillWriter {
    pub(crate) fn new(directory: &Path) -> Result<Self> {
        Self::with_limit(directory, SESSION_OUTPUT_BYTES)
    }

    fn with_limit(directory: &Path, limit: usize) -> Result<Self> {
        create_private_directory(directory, true)?;
        let path = directory.join(format!("output-{}.txt", Uuid::new_v4().simple()));
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let file = options
            .open(path.with_extension("partial"))
            .context("Could not create spilled output file")?;
        Ok(Self {
            limit,
            file: BufWriter::new(file),
            path,
            bytes: 0,
            newlines: 0,
            ended_with_newline: false,
            committed: false,
        })
    }

    pub(crate) fn append(&mut self, text: &str) -> Result<()> {
        if text.len() > self.limit.saturating_sub(self.bytes) {
            bail!("Full output unavailable. Exceeded the {} byte session limit.", self.limit);
        }
        self.file
            .write_all(text.as_bytes())
            .context("Could not write spilled output")?;
        self.bytes += text.len();
        self.newlines += text
            .as_bytes()
            .iter()
            .filter(|&&byte| byte == b'\n')
            .count();
        if !text.is_empty() {
            self.ended_with_newline = text.ends_with('\n');
        }
        Ok(())
    }

    pub(crate) fn finish(mut self) -> Result<String> {
        self.file
            .flush()
            .context("Could not finish spilled output")?;
        let lines = self.newlines + usize::from(self.bytes > 0 && !self.ended_with_newline);
        let directory = self.path.parent().expect("spill directory");
        let mut files = Vec::new();
        let mut total = self.bytes as u64;
        for path in spill_paths(directory)? {
            let metadata = fs::symlink_metadata(&path)?;
            total = total.saturating_add(metadata.len());
            files.push((metadata.modified()?, path, metadata.len()));
        }
        files.sort();
        for (_, path, size) in files {
            if total <= self.limit as u64 { break; }
            fs::remove_file(path)?;
            total -= size;
        }
        fs::rename(self.path.with_extension("partial"), &self.path)?;
        self.committed = true;
        Ok(format!(
            "Full output: {} ({} bytes, {lines} {}). Oldest outputs expire at the session storage limit.",
            self.path.display(),
            self.bytes,
            if lines == 1 { "line" } else { "lines" },
        ))
    }
}

impl Drop for SpillWriter {
    fn drop(&mut self) {
        if !self.committed {
            let _ = fs::remove_file(self.path.with_extension("partial"));
        }
    }
}

/// Retains a bounded head and tail while streaming the complete transcript to disk on overflow.
pub(crate) struct OutputCapture<'a> {
    directory: Option<&'a Path>,
    head_limit: usize,
    tail_limit: usize,
    total: usize,
    head: String,
    tail: String,
    writer: Option<SpillWriter>,
    error: Option<anyhow::Error>,
}

impl<'a> OutputCapture<'a> {
    pub(crate) fn new(directory: Option<&'a Path>, head_limit: usize, tail_limit: usize) -> Self {
        Self {
            directory,
            head_limit,
            tail_limit,
            total: 0,
            head: String::new(),
            tail: String::new(),
            writer: None,
            error: None,
        }
    }

    pub(crate) fn append(&mut self, text: &str) {
        let limit = self.head_limit + self.tail_limit;
        let old_total = self.total;
        self.total += text.len();
        if self.total <= limit {
            self.head.push_str(text);
            return;
        }

        if old_total <= limit {
            if let Some(directory) = self.directory {
                match SpillWriter::new(directory).and_then(|mut writer| {
                    writer.append(&self.head)?;
                    Ok(writer)
                }) {
                    Ok(writer) => self.writer = Some(writer),
                    Err(error) => self.error = Some(error),
                }
            }
            if self.head.len() < self.head_limit {
                let max = (self.head_limit - self.head.len()).min(text.len());
                let end = (0..=max)
                    .rev()
                    .find(|&index| text.is_char_boundary(index))
                    .unwrap_or(0);
                self.head.push_str(&text[..end]);
                self.tail.push_str(&text[end..]);
            } else {
                let end = (0..=self.head_limit)
                    .rev()
                    .find(|&index| self.head.is_char_boundary(index))
                    .unwrap_or(0);
                self.tail = self.head.split_off(end);
                self.tail.push_str(text);
            }
        } else {
            self.tail.push_str(text);
        }
        let start = self.tail.len().saturating_sub(self.tail_limit);
        let boundary = (start..=self.tail.len())
            .find(|&index| self.tail.is_char_boundary(index))
            .unwrap_or(self.tail.len());
        self.tail.drain(..boundary);

        if let Some(writer) = &mut self.writer {
            if let Err(error) = writer.append(text) {
                self.writer = None;
                self.error = Some(error);
            }
        }
    }

    pub(crate) fn finish(mut self) -> String {
        if self.total <= self.head_limit + self.tail_limit {
            return self.head;
        }
        let omitted = self.total - self.head.len() - self.tail.len();
        let mut preview = format!(
            "{}\n... [truncated {omitted} bytes of middle output to protect local KV cache] ...\n{}",
            self.head, self.tail
        );
        if let Some(writer) = self.writer.take() {
            match writer.finish() {
                Ok(summary) => {
                    preview.push_str("\n\n");
                    preview.push_str(&summary);
                }
                Err(error) => self.error = Some(error),
            }
        }
        if let Some(error) = self.error {
            preview.push_str(&format!("\nCould not save full output: {error:#}"));
        }
        preview
    }
}

pub(crate) fn attach_full_output(
    mut preview: String,
    full_output: &str,
    directory: Option<&Path>,
) -> String {
    if preview == full_output {
        return preview;
    }
    let Some(directory) = directory else {
        return preview;
    };
    let result = SpillWriter::new(directory).and_then(|mut writer| {
        writer.append(full_output)?;
        writer.finish()
    });
    preview.push_str("\n\n");
    match result {
        Ok(summary) => preview.push_str(&summary),
        Err(error) => preview.push_str(&format!("Could not save full output: {error:#}")),
    }
    preview
}

fn create_private_directory(path: &Path, allow_existing: bool) -> Result<()> {
    let mut builder = DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    match builder.create(path) {
        Ok(()) => Ok(()),
        Err(error) if allow_existing && error.kind() == std::io::ErrorKind::AlreadyExists => {
            if fs::symlink_metadata(path)?.file_type().is_dir() {
                Ok(())
            } else {
                bail!("Spilled output path is not a directory: {}", path.display())
            }
        }
        Err(error) => Err(error).with_context(|| format!("Cannot create {}", path.display())),
    }
}

fn spill_paths(directory: &Path) -> Result<Vec<PathBuf>> {
    match fs::symlink_metadata(directory) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.into()),
        Ok(meta) if !meta.file_type().is_dir() => {
            bail!(
                "Spilled output path is not a directory: {}",
                directory.display()
            )
        }
        Ok(_) => {}
    }
    let mut files = Vec::new();
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        if !entry.file_type()?.is_file() {
            continue;
        }
        let name = entry.file_name();
        let is_spill = name
            .to_str()
            .and_then(|name| name.strip_prefix("output-"))
            .and_then(|name| name.strip_suffix(".txt"))
            .is_some_and(|id| id.len() == 32 && id.bytes().all(|byte| byte.is_ascii_hexdigit()));
        if is_spill {
            files.push(entry.path());
        }
    }
    Ok(files)
}

pub(crate) fn rewrite_reference(message: &mut crate::runner::ChatMessage, from: &Path, to: &Path) {
    if message.role != "tool" {
        return;
    }
    let Some(content) = &mut message.content else {
        return;
    };
    let source = format!(
        "Full output: {}{}",
        from.display(),
        std::path::MAIN_SEPARATOR
    );
    if content.lines().any(|line| line.starts_with(&source)) {
        let target = format!("Full output: {}{}", to.display(), std::path::MAIN_SEPARATOR);
        *content = content
            .split_inclusive('\n')
            .map(|line| {
                if let Some(suffix) = line.strip_prefix(&source) {
                    format!("{target}{suffix}")
                } else {
                    line.to_string()
                }
            })
            .collect();
    }
}

pub(crate) fn copy_outputs(source: &Path, destination: &Path) -> Result<bool> {
    let paths = spill_paths(source)?;
    if paths.is_empty() {
        return Ok(false);
    }
    create_private_directory(destination, false)?;
    let result = paths.into_iter().try_for_each(|source_path| {
        let name = source_path.file_name().expect("spill file has a name");
        fs::copy(&source_path, destination.join(name))
            .with_context(|| format!("Could not export {}", source_path.display()))?;
        Ok(())
    });
    if result.is_err() {
        let _ = remove_outputs(destination);
    }
    result.map(|()| true)
}

pub(crate) fn remove_outputs(directory: &Path) -> Result<()> {
    for path in spill_paths(directory)? {
        fs::remove_file(path)?;
    }
    match fs::remove_dir(directory) {
        Ok(()) => Ok(()),
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::DirectoryNotEmpty
            ) =>
        {
            Ok(())
        }
        Err(error) => Err(error.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spill_counts_bytes_and_lines_and_exports_and_cleans_up() {
        let temp = tempfile::tempdir().unwrap();
        let source = output_directory(&temp.path().join("session.jsonl"));
        let target = output_directory(&temp.path().join("session.html"));
        let mut writer = SpillWriter::new(&source).unwrap();
        writer.append("é\n").unwrap();
        writer.append("longer").unwrap();
        let path = writer.path.clone();
        let summary = writer.finish().unwrap();
        assert!(summary.contains("9 bytes, 2 lines"));
        fs::write(source.join("unrelated.txt"), "keep").unwrap();
        copy_outputs(&source, &target).unwrap();
        assert_eq!(
            fs::read_to_string(target.join(path.file_name().unwrap())).unwrap(),
            "é\nlonger"
        );
        assert!(!target.join("unrelated.txt").exists());
        remove_outputs(&source).unwrap();
        assert!(!path.exists());
        assert!(source.join("unrelated.txt").exists());
    }

    #[test]
    fn streaming_capture_keeps_bounded_utf8_preview_and_entire_spill() {
        let temp = tempfile::tempdir().unwrap();
        let mut capture = OutputCapture::new(Some(temp.path()), 3, 3);
        capture.append("é");
        capture.append("é -- middle -- ");
        capture.append("éé");
        assert!(capture.head.len() <= 3);
        assert!(capture.tail.len() <= 3);
        let preview = capture.finish();
        assert!(preview.starts_with("é\n"));
        assert!(!preview.contains(" -- middle -- "));
        let file = fs::read_dir(temp.path())
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        assert_eq!(fs::read_to_string(file).unwrap(), "éé -- middle -- éé");
    }

    #[test]
    fn session_limit_evicts_only_completed_outputs_in_this_session() {
        let temp = tempfile::tempdir().unwrap();
        let directory = temp.path().join("one");
        let save = |dir: &Path, text: &str| {
            let mut writer = SpillWriter::with_limit(dir, 10).unwrap();
            writer.append(text).unwrap();
            let path = writer.path.clone();
            writer.finish().unwrap();
            path
        };
        let other = save(&temp.path().join("two"), "other");
        let first = save(&directory, "12345");
        let file = File::open(&first).unwrap();
        file.set_modified(std::time::SystemTime::UNIX_EPOCH).unwrap();
        let second = save(&directory, "67890");
        let mut pending = SpillWriter::with_limit(&directory, 10).unwrap();
        pending.append("partial").unwrap();
        let third = save(&directory, "XYZ");
        assert!(!first.exists());
        assert_eq!(fs::read_to_string(other).unwrap(), "other");
        assert_eq!(fs::read_to_string(second).unwrap(), "67890");
        assert_eq!(fs::read_to_string(third).unwrap(), "XYZ");
        assert!(pending.append("too large").is_err());
        drop(pending);
        assert_eq!(fs::read_dir(&directory).unwrap().count(), 2);
    }

    #[test]
    fn dropping_incomplete_spill_removes_partial_output() {
        let temp = tempfile::tempdir().unwrap();
        let mut writer = SpillWriter::new(temp.path()).unwrap();
        writer.append("partial").unwrap();
        let path = writer.path.clone();
        drop(writer);
        assert!(!path.exists());
    }
}
