use super::{LineBuffer, format_at_mention};
use std::path::Path;

#[derive(Default)]
pub(super) struct Menu {
    entries: Vec<(String, String)>,
    start: usize,
    selected: usize,
    pub moved: bool,
}

impl Menu {
    pub fn active(&self) -> bool {
        !self.entries.is_empty()
    }

    pub fn commands(input: &LineBuffer, commands: &[(String, String)]) -> Self {
        if input.chars.first() != Some(&'/')
            || input.cursor != input.chars.len()
            || input.chars.iter().any(char::is_ascii_whitespace)
        {
            return Self::default();
        }
        let query = input.text().to_lowercase();
        let mut entries = Vec::new();
        for (name, help) in commands {
            if !name.starts_with('/') || name.chars().any(|c| c.is_control() || c.is_whitespace()) {
                continue;
            }
            let key = name.to_lowercase();
            // Prefer a prefix, then consecutive letters anywhere in the name.
            if let Some(pos) = key[1..].find(&query[1..]) {
                entries.push((pos, (name.clone(), help.clone())));
            }
        }
        entries.sort_by(|(a, x), (b, y)| a.cmp(b).then_with(|| x.0.cmp(&y.0)));
        Self {
            entries: entries.into_iter().map(|(_, pair)| pair).collect(),
            ..Self::default()
        }
    }

    pub fn paths(input: &mut LineBuffer, cwd: &Path) -> Self {
        let start = input.chars[..input.cursor]
            .iter()
            .rposition(|c| c.is_whitespace())
            .map_or(0, |i| i + 1);
        let mention = input.chars.get(start) == Some(&'@');
        let entries = input
            .complete_at_cursor(cwd)
            .into_iter()
            .filter(|s| !s.chars().any(char::is_control))
            .map(|s| {
                (
                    if mention { format_at_mention(&s) } else { s },
                    String::new(),
                )
            })
            .collect();
        Self {
            entries,
            start,
            ..Self::default()
        }
    }

    pub fn step(&mut self, up: bool) {
        let n = self.entries.len();
        self.selected = (self.selected + if up { n - 1 } else { 1 }) % n;
        self.moved = true;
    }

    pub fn accept(&self, input: &mut LineBuffer) {
        let replacement = &self.entries[self.selected].0;
        let mut word = replacement.clone();
        if !word.ends_with('/') && input.cursor == input.chars.len() {
            word.push(' ');
        }
        input.replace_span(self.start, input.cursor, &word);
    }

    pub fn rows(&self, limit: usize) -> impl ExactSizeIterator<Item = (bool, &str, &str)> {
        let first = (self.selected + 1).saturating_sub(limit);
        self.entries
            .iter()
            .enumerate()
            .skip(first)
            .take(limit)
            .map(|(i, (name, help))| (i == self.selected, name.as_str(), help.as_str()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_only_at_the_command_and_keeps_the_selection_visible() {
        let entries = [
            ("/reopen".into(), "Open".into()),
            ("/open".into(), "Read".into()),
        ];
        let mut input = LineBuffer::new();
        input.set_text("/op");
        let mut list = Menu::commands(&input, &entries);
        assert_eq!(list.rows(1).next(), Some((true, "/open", "Read")));
        list.step(true);
        assert_eq!(list.rows(1).next(), Some((true, "/reopen", "Open")));
        list.accept(&mut input);
        assert_eq!(input.text(), "/reopen ");
        assert!(!Menu::commands(&input, &entries).active());
        input.set_text("see /op");
        assert!(!Menu::commands(&input, &entries).active());
    }

    #[test]
    fn a_path_choice_replaces_only_the_token_after_the_common_prefix_expands() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["main.rs", "main.md"] {
            std::fs::write(dir.path().join(name), "").unwrap();
        }
        let mut input = LineBuffer::new();
        input.set_text("read ma");
        let mut list = Menu::paths(&mut input, dir.path());
        assert_eq!(input.text(), "read main.");
        list.step(false);
        list.accept(&mut input);
        assert_eq!(input.text(), "read main.rs ");
    }
}
