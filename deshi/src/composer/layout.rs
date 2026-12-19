use super::LineBuffer;
use unicode_width::UnicodeWidthChar;

/// Offsets into the unmodified draft. Physical rows are only a display detail.
pub(super) struct Layout {
    starts: Vec<usize>,
    cursor: usize,
    column: usize,
}

fn display(c: char) -> char {
    if c.is_control() { ' ' } else { c }
}

fn cells(c: char) -> usize {
    display(c).width().unwrap_or(1)
}

impl Layout {
    pub fn new(input: &LineBuffer, width: usize) -> Self {
        let mut starts = vec![0];
        let mut columns = 0;
        for (i, &ch) in input.chars.iter().enumerate() {
            if ch == '\n' {
                starts.push(i + 1);
                columns = 0;
                continue;
            }
            let size = cells(ch);
            if columns > 0 && columns + size > width {
                starts.push(i);
                columns = 0;
            }
            columns += size;
        }
        let cursor = starts.partition_point(|&start| start <= input.cursor) - 1;
        let column = input.chars[starts[cursor]..input.cursor]
            .iter()
            .copied()
            .map(cells)
            .sum();
        Self {
            starts,
            cursor,
            column,
        }
    }

    pub fn adjacent(&self, input: &LineBuffer, up: bool) -> Option<usize> {
        self.offset(input, up, 1)
    }

    pub fn offset(&self, input: &LineBuffer, up: bool, rows: usize) -> Option<usize> {
        let target = if up {
            self.cursor.saturating_sub(rows)
        } else {
            (self.cursor + rows).min(self.starts.len() - 1)
        };
        if target == self.cursor {
            return None;
        }
        let start = *self.starts.get(target)?;
        let end = self
            .starts
            .get(target + 1)
            .map_or(input.chars.len(), |i| i - 1);
        let mut left = self.column;
        for i in start..end {
            let Some(rest) = left.checked_sub(cells(input.chars[i])) else {
                return Some(i);
            };
            left = rest;
        }
        Some(end)
    }

    pub fn window(&self, input: &LineBuffer, limit: usize) -> Window {
        let first = (self.cursor + 1).saturating_sub(limit);
        let end = (first + limit).min(self.starts.len());
        let lines = (first..end)
            .map(|row| {
                let from = self.starts[row];
                let to = self
                    .starts
                    .get(row + 1)
                    .copied()
                    .unwrap_or(input.chars.len());
                input.chars[from..to]
                    .iter()
                    .copied()
                    .take_while(|&c| c != '\n')
                    .map(display)
                    .collect()
            })
            .collect();
        Window {
            lines,
            clipped: first > 0 || end < self.starts.len(),
            row: self.cursor - first,
            column: self.column,
        }
    }
}

pub(super) struct Window {
    pub lines: Vec<String>,
    pub clipped: bool,
    pub row: usize,
    pub column: usize,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cursor_tracks_wraps_and_empty_lines_in_terminal_cells() {
        let mut buffer = LineBuffer::new();
        buffer.set_text("a界b界\n\nab\u{301}");
        let layout = Layout::new(&buffer, 4);
        let visible = layout.window(&buffer, 3);
        assert!(visible.clipped);
        assert_eq!(layout.offset(&buffer, true, 10), Some(1));
        assert_eq!(layout.offset(&buffer, false, 10), None);
        assert_eq!(visible.lines, ["界", "", "ab\u{301}"]);
        assert_eq!((visible.row, visible.column), (2, 2));
        buffer.cursor = 3;
        let layout = Layout::new(&buffer, 4);
        assert_eq!(layout.adjacent(&buffer, true), Some(0));
        assert_eq!(layout.window(&buffer, 4).lines[0], "a界b");
    }
}
