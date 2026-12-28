import Foundation

/// Reads a harness's composer off its screen, to end a draft hold that no hook will end. A turn the harness
/// refuses before its submit hook (a usage limit, an auth error, a crash) takes the owner's text out of the
/// composer and reports nothing, so the bus would hold its queue for good (D18).
///
/// It answers only from what it knows for sure: the composer row of a harness it has a rule for, empty or
/// showing that harness's own placeholder (alone, or padded out to a hint the harness drew at the right edge),
/// with nothing in the row under it. Anything else, a placeholder a
/// later version brings, a draft over two rows, a screen scrolled away, a harness with no rule, is not shown
/// empty, and the hold stays. A miss costs only the old behaviour; a false yes would type into the owner's text.
public enum Composer {
    struct Rule {
        /// What the composer row starts with.
        var marks: [String]
        /// What the harness shows in an empty composer. Taken from the harness itself, not guessed.
        var placeholders: Set<String>
        /// The harness draws a hint at the right edge of its composer's row, after its placeholder and its
        /// own padding (Codex near a usage limit), so a placeholder followed by two spaces is still empty.
        /// Only where that was seen: for any other harness the owner's text after a placeholder is a draft
        /// (the second read of #113, on agy's mode sentences).
        var hintAfterPlaceholder = false

        func empty(_ text: String) -> Bool {
            text.isEmpty || placeholders.contains(text) ||
                (hintAfterPlaceholder && placeholders.contains { text.hasPrefix($0 + "  ") })
        }
    }

    /// Codex 0.166.0: the composer is `› ` and its placeholders are in the binary. Claude Code: `❯` and a
    /// no-break space, and nothing after it. agy 1.5.9 (D38, read off its screens in a pty): `> `, between
    /// two ruled lines as Claude Code's, with its mode as the placeholder (`agyModes`); its dialogs and its question take the
    /// composer's place, their highlighted choice marked `> 1.`.
    static func rule(for kind: HarnessKind) -> Rule? {
        switch kind {
        case .codex: return Rule(marks: ["›"], placeholders: ["Ask Codex to do anything", "Ask a follow-up question"],
                                 hintAfterPlaceholder: true)
        case .claude: return Rule(marks: ["❯", ">"], placeholders: [])
        case .agy: return Rule(marks: [">"], placeholders: agyModes)
        case .deshi: return Rule(marks: ["❯"], placeholders: [])
        case .pi, .runner, .shell: return nil
        }
    }

    /// What agy writes in its empty composer in each mode but its plain one: Auto, its own default, shows
    /// until the first prompt (a pty on 2026-11-16); the others are in agy 1.5.9's binary.
    static let agyModes: Set<String> = ["Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
                                        "Accept-edits mode: file edits auto-approved (shift+tab to cycle)",
                                        "Plan mode: research & plan only (shift+tab to cycle)",
                                        "Best-of-N mode: fork into parallel arms and pick a winner (shift+tab to cycle)"]

    /// Whether the rows under a harness's composer are set in. agy draws its status line from the first
    /// column (the pane's own line, `dojo statusline agy`, and any line of the owner's); Claude Code and
    /// Codex set theirs in.
    static func footerSetIn(_ kind: HarnessKind) -> Bool { kind != .agy && kind != .deshi }

    /// The composer sits at the foot of the screen, under the transcript.
    static let footRows = 12

    /// How far up from the foot `shown` looks: a message the bus pasted can fill many rows of the composer.
    static let shownFootRows = 40
    /// How many rows either harness has under its composer: its status lines and a hint row, with room to
    /// spare. More than that under the lowest mark is a transcript or a dialog, not a footer.
    static let footerRows = 4
    /// What a dialog says about its keys, in either harness, and no footer does: read off Codex's own menu
    /// ("enter select · esc back") and its approval, and off Claude Code's dialogs. Lowercase.
    static let dialogKeyHints = ["enter select", "enter to select", "enter to confirm", "press enter", "esc back",
                                 "esc to cancel", "esc to go back", "tab to amend", "to navigate", "(y/n)", "[y/n]"]
    /// What each harness writes in its composer in place of a long paste, up to the part that changes.
    static func standIn(for kind: HarnessKind) -> String { kind == .codex ? "[Pasted Content " : "[Pasted text #" }
    /// A hint row a harness shows under its composer once text has been pasted, which was not there before:
    /// read off panes of both on 2026-11-15. Codex shows its own only while it works; idle, its hint row just
    /// loses a part.
    static func hintsAfterAPaste(for kind: HarnessKind) -> [String] {
        switch kind {
        case .claude: return ["paste again to expand"]
        case .codex: return ["tab to queue message"]
        case .pi, .agy, .deshi, .runner, .shell: return []
        }
    }

    /// What a harness writes in a free composer that holds no typed text, where that is not an empty one by
    /// `shownEmpty`: Claude Code's row once a message is queued behind the turn it is working on, read off a
    /// pane on 2026-11-15. It is known where the bus asks what the owner's Enter did with the text it
    /// pasted, and where a draft hold ends: on an empty composer, or on this row after the owner's Enter
    /// with no key of theirs since (D71).
    static func rowsOfAComposerTheTextLeft(for kind: HarnessKind) -> [String] {
        kind == .claude ? ["Press up to edit queued messages"] : []
    }

    /// What the bus saw of a composer when it typed into it: what the composer's row said after its mark, and
    /// the rows under it. The Enter is pressed against this.
    public struct Look: Equatable, Sendable {
        public var composer: String
        public var under: [String]
        public var headHidden: Bool

        public init(composer: String, under: [String], headHidden: Bool = false) {
            self.composer = composer
            self.under = under
            self.headHidden = headHidden
        }
    }

    /// Whether the screen shows the harness's composer as the place typed text goes right now (D35.1). The
    /// bus types a message, and presses its Enter, only into a composer it can see: a permission prompt or
    /// any other dialog takes the composer off the screen, and the bus knew of one only from a hook, which
    /// can be lost. Nil for a harness with no rule, which is typed into as before.
    ///
    /// A wrong "no" costs a held message, which the pane's header shows and the owner can act on; a wrong
    /// "yes" types into a dialog. So the rule is about what stands at the foot of the screen, and it says yes
    /// only to a composer that is the last thing there:
    ///
    /// - The lowest row that starts, in the first column, with the composer's mark is the composer or nothing
    ///   is. A dialog's highlighted choice carries the same mark, so a row that reads as a numbered choice
    ///   ("1. Yes", or "1." where a narrow pane cut it) is not a composer. Rows set in, such as the later
    ///   rows of a long message, are never taken for a mark.
    /// - Claude Code and agy draw their composer between two ruled lines; Codex draws it after an empty row.
    ///   Under agy's, background commands, timers and agents have a row each, between ruled lines of their
    ///   own (`afterTaskRows`): they are neither the composer nor its footer.
    /// - Before the bus has typed anything, the composer is one row, and it does not already hold a paste.
    /// - After it has pasted (`afterPaste`), the composer must hold what it pasted: `pasted` itself, row by
    ///   row, or the harness's stand-in for a long paste ("[Pasted text #3 +4 lines]", "[Pasted Content 1200
    ///   chars]"). A stand-in that was in the composer already says nothing about this paste: a composer
    ///   that shows one is not typed into, and at the Enter the composer's row must not be what it was at the
    ///   look before the paste (`before`). A composer that holds anything else, or nothing yet, is not
    ///   pressed Enter on: the text has not arrived there, or something else has.
    /// - Under the composer stand at most `footerRows` rows, every one set in as both harnesses set their
    ///   status and hint rows (agy's status line stands in the first column: `footerSetIn`), none a numbered
    ///   choice, none the frame of a dialog, none with a dialog's key
    ///   hint as whole words outside a path. The rows themselves cannot be known word for word: the status line is the owner's own, and
    ///   the hint row changes.
    /// - After the paste, no row under the composer may be new since `before`: a dialog can open under a
    ///   composer that stays on the screen. A row is not new when it is one that was there, each run of
    ///   digits read as one sign (a status line counts on), or that row with whole parts taken away (a hint
    ///   row loses a part when text arrives), or one of the harness's own hint rows after a paste, word for
    ///   word. A row that has gained anything is new. The rows are matched one for one, in their order, so
    ///   a row that was added is new whatever it says.
    /// - Where the terminal says which line its cursor is on (`cursorLine`), the cursor must be on the
    ///   composer: a dialog moves it. Whether a harness keeps its cursor there has to be seen in a real pane
    ///   first, so the bus passes it only for the harnesses it is told to (`Bus.cursorEvidence`).
    ///
    /// Without `pasted` an `afterPaste` reading goes by the shape alone. `screen` is read row by row;
    /// `lines` are the terminal's own lines, where rows it wrapped are already joined.
    public static func shown(kind: HarnessKind, screen: String, afterPaste: Bool = false, pasted: String? = nil) -> Bool? {
        shown(kind: kind, lines: screen.components(separatedBy: "\n"), cursorLine: nil, afterPaste: afterPaste, pasted: pasted)
    }

    public static func shown(kind: HarnessKind, lines: [String], cursorLine: Int?, afterPaste: Bool = false,
                             pasted: String? = nil, before: Look? = nil,
                             alternate: Bool? = nil, columns: Int? = nil) -> Bool? {
        guard rule(for: kind) != nil else { return nil }
        return read(kind: kind, lines: lines, cursorLine: cursorLine, alternate: alternate, columns: columns,
                    afterPaste: afterPaste, pasted: pasted, before: before) != nil
    }

    /// The composer as it stands before the bus types into it; nil when it may not type there.
    public static func look(kind: HarnessKind, lines: [String], cursorLine: Int?,
                            alternate: Bool? = nil, columns: Int? = nil) -> Look? {
        read(kind: kind, lines: lines, cursorLine: cursorLine, alternate: alternate, columns: columns,
             afterPaste: false, pasted: nil, before: nil)
    }

    /// The composer as it stands holding what the bus pasted, with the rows under it as they are now; nil
    /// when it does not hold that, or the rows under it show a dialog. The rows are not held against the
    /// look before the paste here: `footerUnchanged` does that.
    public static func holding(kind: HarnessKind, lines: [String], cursorLine: Int?, pasted: String, before: Look?,
                               alternate: Bool? = nil, columns: Int? = nil) -> Look? {
        read(kind: kind, lines: lines, cursorLine: cursorLine, alternate: alternate, columns: columns,
             afterPaste: true, pasted: pasted, before: before, compareFooter: false)
    }

    /// Whether the rows under the composer are the ones from before the paste, one for one: each row now is
    /// a different row from before (`wasThere`), in their order, so there cannot be more of them than
    /// before. One of the harness's own hint rows after a paste stands in the place of one row from before.
    /// A row that was added holds the Enter even when it reads like part of an old one.
    public static func footerUnchanged(_ now: [String], since before: [String], kind: HarnessKind) -> Bool {
        let hints = hintsAfterAPaste(for: kind)
        var next = 0
        for row in now {
            if hints.contains(row) {
                guard next < before.count else { return false }
                next += 1
            } else if let found = before[next...].firstIndex(where: { wasThere(row, $0) }) {
                next = found + 1
            } else {
                return false
            }
        }
        return true
    }

    /// How many characters in a row a text must have in common with what the bus pasted to be taken for
    /// that paste, edited.
    static let editedRun = 8

    /// Whether `text` holds a run of `editedRun` characters or more that `pasted` also holds, blanks apart:
    /// then it is the paste with something changed, added or taken away, not something the harness wrote.
    /// A suggestion of the harness's that happens to repeat that much of a message reads as an edit too.
    static func sharesARun(with pasted: String, _ text: String) -> Bool {
        let a = echoScalars(pasted)
        let b = echoScalars(text)
        guard a.count >= editedRun, b.count >= editedRun else { return false }
        var runs = Set<[Unicode.Scalar]>()
        for at in 0...(a.count - editedRun) { runs.insert(Array(a[at..<(at + editedRun)])) }
        return (0...(b.count - editedRun)).contains { runs.contains(Array(b[$0..<($0 + editedRun)])) }
    }

    /// Match the visible echo without changing what the receiving pane gets.
    /// Keep joiners, combining marks and emoji presentation sequences distinct.
    private static func echoScalars(_ text: String) -> [Unicode.Scalar] {
        var visible: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x180E, 0x200B, 0x200E, 0x200F, 0x2060...0x2064, 0xFEFF:
                continue   // zero-width formatting and invisible math operators
            case 0xFE0F where visible.last?.properties.isEmoji != true:
                continue   // SwiftTerm drops VS16 after a non-emoji base
            default:
                if !scalar.properties.isWhitespace { visible.append(scalar) }
            }
        }
        return visible
    }

    public static func sameText(_ a: String, _ b: String) -> Bool {
        echoScalars(a) == echoScalars(b)
    }

    private static func read(kind: HarnessKind, lines: [String], cursorLine: Int?, alternate: Bool?, columns: Int?,
                             afterPaste: Bool, pasted: String?, before: Look?, compareFooter: Bool = true) -> Look? {
        guard let rule = rule(for: kind) else { return nil }
        let blank = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{a0}")).union(.newlines)
        var lines = lines
        while let last = lines.last, last.trimmingCharacters(in: blank).isEmpty { lines.removeLast() }
        let dropped = max(lines.count - shownFootRows, 0)
        let rawFoot = Array(lines.suffix(shownFootRows))
        let foot: [(text: String, setIn: Bool)] = rawFoot.map { line in
            (line.trimmingCharacters(in: blank), line.unicodeScalars.first.map(blank.contains) ?? false)
        }
        /// What follows the mark on a row that starts with it in the first column.
        func afterMark(_ at: Int) -> String? {
            guard !foot[at].setIn, let mark = rule.marks.first(where: { foot[at].text.hasPrefix($0) }) else { return nil }
            return String(foot[at].text.dropFirst(mark.count)).trimmingCharacters(in: blank)
        }
        let marked = foot.indices.last(where: { afterMark($0) != nil })
        let at: Int         // the composer's first row on the screen
        let first: String   // what it shows, after the mark
        var end: Int        // the first row under the composer: its footer starts here
        var block: Int      // the first row that is not the composer's own text
        var headHidden = false
        if kind == .claude, afterPaste, let pasted,
           let top = foot.indices.last(where: { isCappedRule(foot[$0].text, "↑") }), top > (marked ?? -1) {
            // D41: Claude Code caps its composer's height. Its top ruled line says how many rows are above
            // ("─── ↑ 3 more ───"), the row with the mark is among them, and what shows is the end of the
            // text, set in, over the closing ruled line. At 10 rows tall (D43) the closing ruled line and
            // footer can be clipped below the viewport; accept when every remaining row down to the bottom
            // is indented composer body and matches the exact end of `pasted`.
            let closing = foot.indices.first(where: { $0 > top && isRuledLine(foot[$0].text) })
            let tailEnd: Int
            if let closing {
                tailEnd = closing
                (end, block) = (closing + 1, closing)
            } else {
                let body = foot[(top + 1)...]
                guard !body.isEmpty,
                      body.allSatisfy({ $0.setIn && !startsWithBoxDrawing($0.text) && !isNumberedChoice($0.text) })
                else { return nil }
                tailEnd = foot.count
                (end, block) = (foot.count, foot.count)
            }
            let shown = foot[(top + 1)..<tailEnd].map(\.text)
            guard !shown.isEmpty,
                  ShownPart(rows: shown, above: true, below: false).isPart(of: pasted) else { return nil }
            headHidden = true
            (at, first) = (top + 1, shown[0])
        } else if kind == .claude, afterPaste, let pasted, marked == nil, alternate == false,
                  let closing = foot.indices.last(where: { isRuledLine(foot[$0].text) }),
                  !foot[..<closing].isEmpty,
                  !foot[..<closing].contains(where: { isRuledLine($0.text) || isCappedRule($0.text, "↓") }),
                  closing + 1 < foot.count {
            // Shape 3 (primary buffer only): the top ruled line and `❯` scrolled above row 0 of the viewport,
            // leaving indented continuation rows starting from row 0 down to `closing` and the footer below it.
            let body = foot[0..<closing]
            guard let topText = body.first, !topText.text.isEmpty,
                  body.allSatisfy({ $0.text.isEmpty || ($0.setIn && !startsWithBoxDrawing($0.text) && !isNumberedChoice($0.text)) })
            else { return nil }
            let shown = body.map(\.text)
            guard bare(shown.joined()).count >= editedRun,
                  ShownPart(rows: shown, above: true, below: false).isPart(of: pasted) else { return nil }
            headHidden = true
            (at, first, end, block) = (0, shown[0], closing + 1, closing)
        } else {
            guard let row = marked, let text = afterMark(row), !isNumberedChoice(text) else { return nil }
            at = row
            if kind == .codex && text.hasPrefix("Waiting for startup") { return nil }
            first = text
            let standIn = Composer.standIn(for: kind)
            /// The composer's rows from `at` to `end`, without the mark.
            func rows(to end: Int) -> [String] { [first] + foot[(at + 1)..<max(end, at + 1)].map(\.text) }
            func arrived(_ rows: [String]) -> Bool {
                if let pasted {
                    let partial = kind == .agy
                    if partial, let sp = shownPart(rows), sp.above { headHidden = true }
                    return Composer.arrived(pasted, rows: rows, standIn: standIn, before: before, partial: partial)
                }
                return true
            }
            switch kind {
            case .claude, .agy:
                // Primary-screen pastes tall enough to scroll the top ruled line off row 0 leave `❯` at `at == 0`.
                let topScrolledOff = kind == .claude && afterPaste && pasted != nil && at == 0 && alternate == false
                guard topScrolledOff || (at > 0 && isRuledLine(foot[at - 1].text)),
                      let closing = foot.indices.first(where: { $0 > at && isRuledLine(foot[$0].text) }) else { return nil }
                if afterPaste {
                    guard arrived(rows(to: closing)) else { return nil }
                } else if closing != at + 1 || isStandIn(first, standIn) {
                    return nil
                }
                block = closing
                end = kind == .agy ? afterTaskRows(foot, from: closing + 1) : closing + 1
            case .codex:
                // Codex 0.177.4 draws two full-width rules when it gets no
                // terminal background colour. A frame by itself could be a
                // menu. Require a known empty input or the actual paste.
                func fullRule(_ i: Int) -> Bool {
                    guard rawFoot.indices.contains(i), let columns, columns >= 8 else { return false }
                    return rawFoot[i].count == columns && rawFoot[i].allSatisfy { $0 == "─" }
                }
                let framed = fullRule(at - 1)
                guard framed || at == 0 || foot[at - 1].text.isEmpty else { return nil }
                if framed, !(afterPaste && pasted != nil), !rule.empty(first) { return nil }
                if afterPaste, let pasted {
                    if first.hasSuffix("↑"), !bare(pasted).hasSuffix("↑"), at + 1 < foot.count {
                        // Codex 0.169.0 inline-scrolls multi-line pastes below its placeholder threshold,
                        // drawing `↑` in the last column of the `›` row and separating the footer with an empty row.
                        guard let cols = columns, cols > 0, upArrowColumn(rawFoot[at]) == cols else { return nil }
                        let cleanFirst = String(first.dropLast()).trimmingCharacters(in: blank)
                        guard let last = ((at + 1)..<foot.count).first(where: { endIdx in
                            let slice = foot[(at + 1)..<(endIdx + 1)]
                            guard slice.allSatisfy({ $0.text.isEmpty || ($0.setIn && !startsWithBoxDrawing($0.text) && !isNumberedChoice($0.text)) })
                            else { return false }
                            let afterBox = endIdx + 1
                            if framed { guard fullRule(afterBox) else { return false } }
                            else if afterBox < foot.count, !foot[afterBox].text.isEmpty { return false }
                            let candidate = [cleanFirst] + slice.map(\.text)
                            guard !candidate.contains(where: { $0.hasSuffix("↓") }),
                                  bare(candidate.joined()).count >= editedRun else { return false }
                            return ShownPart(rows: candidate, above: true, below: false).isPart(of: pasted)
                        }) else { return nil }
                        headHidden = true
                        end = last + 1
                    } else {
                        // the pasted text may have empty rows of its own: it ends where it has all been seen
                        guard let last = (at..<foot.count).first(where: { arrived(rows(to: $0 + 1)) }) else { return nil }
                        end = last + 1
                    }
                } else if afterPaste {
                    end = foot.indices.first(where: { $0 > at && (foot[$0].text.isEmpty || !foot[$0].setIn) }) ?? foot.count
                } else {
                    guard framed || at + 1 == foot.count || foot[at + 1].text.isEmpty, !isStandIn(first, standIn) else { return nil }
                    end = at + 1
                }
                block = end
                if framed {
                    guard fullRule(end), end + 1 < foot.count else { return nil }
                    end += 1
                }
            case .deshi:
                let closing = foot.count - 2
                guard at > 0, closing > at,
                      isRuledLine(foot[at - 1].text), isRuledLine(foot[closing].text),
                      foot[closing + 1].text.hasPrefix("Deshi ·") || foot[closing + 1].text.contains(" · ctx ")
                else { return nil }
                // Only an empty single row is ready for delivery. After pasting,
                // require the entire draft, including each wrapped continuation.
                if afterPaste, let pasted {
                    let visible = rows(to: closing)
                    if first.hasPrefix("[paste ") {
                        // Only a bracketed bus paste into an empty editor can
                        // produce this summary. A matching suffix alone is unsafe.
                        let bytes = Data(pasted.utf8)
                        guard pasted.hasPrefix("[from: "), before?.composer.isEmpty == true,
                              first == "[paste \(bytes.count) \(BusRecord.hash(bytes).prefix(20))]",
                              cursorLine == nil || cursorLine == closing - 1 + dropped
                        else { return nil }
                        let tail = echoScalars(visible.dropFirst().joined())
                        let body = echoScalars(pasted)
                        guard !tail.isEmpty, body.suffix(tail.count).elementsEqual(tail) else { return nil }
                        headHidden = true
                    } else {
                        guard sameText(visible.joined(separator: " "), pasted)
                            || (closing == at + 1 && sameText(first.replacingOccurrences(of: "↵", with: "\n"), pasted))
                        else { return nil }
                    }
                } else if closing != at + 1 {
                    return nil
                }
                (end, block) = (closing + 1, closing)
            case .pi, .runner, .shell:
                return nil
            }
        }
        // A short draft can fit entirely above the visible tail without changing
        // its wrap count. Only an empty row or Claude's own idle hint can clear it.
        if kind == .claude, headHidden, let text = before?.composer, !rule.empty(text),
           !rowsOfAComposerTheTextLeft(for: kind).contains(text),
           !(text.hasPrefix("Try \"") && text.hasSuffix("\"")) { return nil }
        block = max(block, at + 1)
        if let cursorLine, !(at..<block).contains(cursorLine - dropped) { return nil }
        let under = foot[min(end, foot.count)...].filter { !$0.text.isEmpty }
        // Some dialogs put the selected answer between rules and the alternative below.
        // Look for both answers together so a draft starting with "Yes" alone is harmless.
        if kind == .claude, let answer = choice(first),
           under.contains(where: { choice($0.text) == !answer }) { return nil }
        guard under.count <= footerRows, under.allSatisfy({ row in
            // set in as a footer is, not a choice, not the frame of a dialog, and without a dialog's key hints
            (row.setIn || !footerSetIn(kind)) && !isNumberedChoice(row.text) && !startsWithBoxDrawing(row.text) && !hasKeyHint(row.text)
        }) else { return nil }
        if afterPaste, compareFooter, let before {
            guard footerUnchanged(under.map(\.text), since: before.under, kind: kind) else { return nil }
        }
        return Look(composer: first, under: under.map(\.text), headHidden: headHidden)
    }

    /// Where the footer under agy's composer starts: after the rows of the tasks agy runs in the
    /// background, one each ("● [07:46:48] sleep 75 running", set in) with a ruled line under them, when they
    /// are there (D38: live on 2026-11-17 the bus held every message to an idle agy pane with an empty
    /// composer while a task ran; read off agy 1.5.9 in a pty). `from` when there are none.
    static func afterTaskRows(_ foot: [(text: String, setIn: Bool)], from: Int) -> Int {
        var at = from
        while at < foot.count, foot[at].setIn, isAgyTaskRow(foot[at].text) { at += 1 }
        guard at > from, at < foot.count, isRuledLine(foot[at].text) else { return from }
        return at + 1
    }

    /// Agents show a name, model and progress, then elapsed time. The progress can change between
    /// paste and Enter. Only skip a whole agent row, and keep holding on dialog hints.
    nonisolated(unsafe) private static let agyAgentRow = #/● Agent\(\S.*\) · \S.* · (?:[0-9]+h)?(?:[0-9]+m)?[0-9]+s/#

    /// Commands and timers start with "● [07:46:48] " and the command or timer description.
    /// agy writes that time in 24 hours on a Mac whose clock shows 12 ("[07:43:22]" at 7:43 in the morning,
    /// "[01:12:07]" after midnight), and cuts a long command short in the one row ("..."). Any other row there
    /// is no task's, and the composer is not read: a miss holds the message, as before (the re-read of #114).
    static func isAgyTaskRow(_ text: String) -> Bool {
        if text.hasPrefix("● Agent(") {
            return text.wholeMatch(of: agyAgentRow) != nil && !hasKeyHint(text)
        }
        guard text.hasPrefix("● ["), let close = text.firstIndex(of: "]") else { return false }
        let time = text[text.index(text.startIndex, offsetBy: 3)..<close].split(separator: ":", omittingEmptySubsequences: false)
        let rest = text[text.index(after: close)...]
        return time.count == 3 && time.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
            && rest.hasPrefix(" ") && !rest.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Whether the composer's rows are what the bus pasted, or the harness's stand-in for it. Row breaks and
    /// spaces are not compared: the harness wraps a long line where it likes.
    static func holds(_ pasted: String, rows: [String], standIn: String) -> Bool {
        arrived(pasted, rows: rows, standIn: standIn, before: nil)
    }

    /// `holds`, against the look before the paste: a stand-in that was in the composer already says nothing
    /// about this paste, so it counts only when the composer's row has changed.
    nonisolated(unsafe) private static let codexCount = #/\[Pasted Content ([0-9]+) chars\]/#
    nonisolated(unsafe) private static let pasteNumber = #/\[Pasted text #[0-9]+(?: \+([0-9]+) lines?)?\]/#
    static func arrived(_ pasted: String, rows: [String], standIn: String, before: Look?, partial: Bool = false) -> Bool {
        if rows.count == 1, isStandIn(rows[0], standIn) {
            let row = rows[0]
            guard row != before?.composer else { return false }
            if let code = row.wholeMatch(of: codexCount), let count = Int(code.1) {
                return count >= 1000 && [pasted.count, pasted.utf8.count, pasted.unicodeScalars.count].contains(count)
            }
            guard let marker = row.wholeMatch(of: pasteNumber) else { return false }
            let breaks = pasted.filter(\.isNewline).count
            if let lines = marker.1 { return breaks > 0 && Int(lines) == breaks + (partial ? 1 : 0) }
            return pasted.count >= 1000 || breaks >= 3
        }
        if partial, let shown = shownPart(rows) { return shown.isPart(of: pasted) }
        return sameText(rows.joined(), pasted)
    }

    /// What a composer taller than the harness lets it be shows of its text: agy (D38, a pty on 2026-11-16)
    /// writes "↑ N more lines" on the composer's first row and "↓ N more lines" on its last for the rows it
    /// does not show. Nil when the rows carry neither.
    struct ShownPart {
        var rows: [String]
        var above: Bool
        var below: Bool
        var text: String { rows.joined() }

        /// Whether the rows shown are this part of `pasted`, blanks apart: its end when only rows above are
        /// hidden, its start when only rows below are, somewhere inside it when both are. At least `editedRun`
        /// characters of it, so that a row or two of punctuation says nothing; a shorter end counts when its
        /// rows are the paste's last lines, one for one (a message whose last lines are a letter or two, the
        /// second read of #114).
        func isPart(of pasted: String) -> Bool {
            let whole = Composer.bare(pasted), part = Composer.bare(text)
            guard !part.isEmpty else { return false }
            switch (above, below) {
            case (true, false):
                guard whole.hasSuffix(part) else { return false }
                if part.count >= Composer.editedRun { return true }
                let shown = rows.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let lines = pasted.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                return Array(lines.suffix(shown.count)) == shown
            case (false, true): return part.count >= Composer.editedRun && whole.hasPrefix(part)
            default: return part.count >= Composer.editedRun && whole.contains(part)
            }
        }
    }

    static func shownPart(_ rows: [String]) -> ShownPart? {
        var rows = rows
        let above = rows.first.map { isMoreLines($0, "↑") } ?? false
        if above { rows.removeFirst() }
        let below = rows.last.map { isMoreLines($0, "↓") } ?? false
        if below { rows.removeLast() }
        guard above || below else { return nil }
        return ShownPart(rows: rows, above: above, below: below)
    }

    /// Display column of the trailing `↑` on a Codex scrolled row (trimmed of trailing spaces).
    static func upArrowColumn(_ rawRow: String) -> Int {
        var end = rawRow.endIndex
        while end > rawRow.startIndex {
            let prev = rawRow.index(before: end)
            if rawRow[prev].unicodeScalars.allSatisfy({ $0.properties.isWhitespace || $0 == "\u{a0}" }) {
                end = prev
            } else {
                break
            }
        }
        var cols = 0
        for scalar in rawRow[..<end].unicodeScalars {
            cols += cellWidth(scalar)
        }
        return cols
    }

    private static func cellWidth(_ s: Unicode.Scalar) -> Int {
        switch s.properties.generalCategory {
        case .nonspacingMark, .enclosingMark: return 0
        default: break
        }
        let v = s.value
        if v == 0x200D || (0xFE00...0xFE0F).contains(v) || (0xE0100...0xE01EF).contains(v) { return 0 }
        if (0x1100...0x115F).contains(v) || v == 0x2329 || v == 0x232A ||
           (0x2E80...0x303E).contains(v) || (0x3040...0xA4CF).contains(v) ||
           (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) ||
           (0xFE10...0xFE19).contains(v) || (0xFE30...0xFE6F).contains(v) ||
           (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) ||
           (0x1F300...0x1FAFF).contains(v) || (0x20000...0x3FFFF).contains(v) {
            return 2
        }
        return 1
    }

    /// "─── ↑ 3 more ───": Claude Code's ruled line over a composer taller than it shows (D41, a pane on
    /// 2026-11-17). A run of box-drawing characters, the arrow, a count, "more", and then the line: box-drawing
    /// characters to its end, or, in a session renamed with /rename, a run of them, the session's name and a last
    /// run that closes the line, as the top line carries the name when nothing is capped ("─── ↑ 4 more ───…───
    /// d42-probe ─", D42; read off Claude Code 2.1.326 at 105 and 60 columns, three box characters before the
    /// arrow at both).
    static func isCappedRule(_ row: String, _ arrow: String) -> Bool {
        let scalars = Array(row.unicodeScalars)
        let box: (Unicode.Scalar) -> Bool = { (0x2500...0x257F).contains($0.value) }
        guard let start = scalars.firstIndex(where: { !box($0) }), start >= 3 else { return false }
        let words = String(String.UnicodeScalarView(scalars[start...])).split(separator: " ", maxSplits: 3).map(String.init)
        guard words.count >= 3, words[0] == arrow, !words[1].isEmpty, words[1].allSatisfy(\.isNumber), words[2] == "more"
        else { return false }
        guard words.count > 3 else { return true }
        let rest = Array(words[3].unicodeScalars)
        return rest.first.map(box) == true && rest.last.map(box) == true
    }

    /// "↑ 6 more lines", "↓ 1 more line": agy's word for rows of its composer it does not show.
    static func isMoreLines(_ row: String, _ arrow: String) -> Bool {
        let words = row.trimmingCharacters(in: .whitespaces).split(separator: " ")
        return words.count == 4 && words[0] == arrow && words[1].allSatisfy(\.isNumber)
            && words[2] == "more" && (words[3] == "lines" || words[3] == "line")
    }

    /// A text without its blanks and line breaks, which a harness lays out as it likes.
    static func bare(_ text: String) -> String {
        String(String.UnicodeScalarView(echoScalars(text)))
    }

    static func isStandIn(_ row: String, _ standIn: String) -> Bool { row.hasPrefix(standIn) && row.hasSuffix("]") }

    /// The unit of the context meter in a footer, built once: the comparison of two footers runs for
    /// every row under every composer the bus looks at, and a pattern given as text to the string's
    /// own replacing is built again at every call.
    static let contextMeterUnit = try! NSRegularExpression(pattern: #"^ctx #% #[kKM]/(?=#[kKM]?( |$))"#)

    /// The parts of a footer row, as both harnesses lay one out: side by side, parted by a middle dot between
    /// spaces or by a gap of two or more spaces (Codex sets a left part and a right part of its hint row that
    /// far apart). Each run of digits is read as one sign whatever its length, so a counter that goes from 9
    /// to 10 is the same part.
    static func parts(_ row: String) -> [String] {
        var out: [String] = []
        for piece in row.components(separatedBy: " · ").flatMap({ $0.components(separatedBy: "  ") }) {
            var part = "", inDigits = false
            for character in piece.trimmingCharacters(in: .whitespaces) {
                let digit = character.isASCII && character.isNumber
                if !digit { part.append(character) } else if !inDigits { part.append("#") }
                inDigits = digit
            }
            // The context meter changes units as its count grows (0/1M to 99k/1M).
            // Match only the counter in that position, retaining all other footer text.
            if part.hasPrefix("ctx #% #") {
                part = Composer.contextMeterUnit.stringByReplacingMatches(in: part, range: NSRange(part.startIndex..., in: part),
                                                                          withTemplate: "ctx #% #/")
            }
            if !part.isEmpty { out.append(part) }
        }
        return out
    }

    /// Whether a row under the composer was there before the paste. It was when, part for part, it is a row
    /// that was there, or that row with whole parts taken away, the rest in their order. A row that has
    /// gained a part, or any text inside one, is new: a dialog's question put after an old hint is not the
    /// old hint.
    static func wasThere(_ row: String, _ before: String) -> Bool {
        let now = parts(row), then = parts(before)
        guard !now.isEmpty else { return false }
        var matched = 0
        for part in then where matched < now.count && part == now[matched] { matched += 1 }
        return matched == now.count
    }

    /// Whether a row carries a dialog's key hint. A hint is whole words: it begins where a word begins (the
    /// start of a part of the row, after a space, or after an opening bracket) and ends where a word ends.
    /// A path is the owner's status and never a hint, whatever the folder is called: it begins at a word
    /// that starts with a tilde or a slash and ends at the next space. A slash inside a word ("↑/↓",
    /// "Esc/Ctrl+C", "(y/n)") begins no path.
    static func hasKeyHint(_ row: String) -> Bool {
        let parts = row.lowercased().components(separatedBy: " · ").flatMap { $0.components(separatedBy: "  ") }
        return parts.contains { piece in
            // A standalone home-relative folder between status separators can include spaces.
            if piece.hasPrefix("~/"), row.contains(" · " + piece + " · ") { return false }
            let part = Array(piece.split(whereSeparator: \.isWhitespace).map { word in
                word.hasPrefix("/") || word.hasPrefix("~") ? "_" : String(word)
            }.joined(separator: " "))
            return dialogKeyHints.contains { hint in
                let words = Array(hint)
                guard part.count >= words.count else { return false }
                return (0...(part.count - words.count)).contains { at in
                    (at == 0 || " ([{".contains(part[at - 1])) && Array(part[at..<(at + words.count)]) == words
                        && !(at + words.count < part.count && part[at + words.count].isLetter)
                }
            }
        }
    }

    /// A row that starts with a run of box-drawing characters, as the lines around Claude Code's composer
    /// do; the line may carry the session's name near its end.
    static func isRuledLine(_ row: String) -> Bool {
        let head = row.unicodeScalars.prefix(8)
        return head.count == 8 && head.allSatisfy { (0x2500...0x257F).contains($0.value) }
    }

    private static func choice(_ label: String) -> Bool? {
        switch label.prefix(7).prefix(while: { $0.isLetter }).lowercased() {
        case "yes", "allow", "accept": return true
        case "no", "deny", "reject": return false
        default: return nil
        }
    }

    /// "1. Yes", "12. Chat about this", and "1." where a narrow pane cut the row after the number: how both
    /// harnesses draw the choices of a dialog.
    static func isNumberedChoice(_ text: String) -> Bool {
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        let rest = text.dropFirst(digits.count)
        return !digits.isEmpty && digits.count <= 2 && (rest == "." || rest.hasPrefix(". "))
    }

    /// A row that begins with a box-drawing character: a ruled line, or the edge of a frame a dialog draws.
    /// Only the beginning counts. A status row can end in a few such characters that a wider line left
    /// behind at the right edge; a pane showed that on 2026-11-15.
    static func startsWithBoxDrawing(_ row: String) -> Bool {
        row.unicodeScalars.first.map { (0x2500...0x257F).contains($0.value) } ?? false
    }

    /// Whether the screen shows the harness's composer empty: its row, with the mark in the first column,
    /// empty or showing the harness's own placeholder, in the composer's own frame. Claude Code's and agy's
    /// stands between two ruled lines: a draft that goes on in the next row has no ruled line there. Codex's
    /// stands after an empty row, and under it come an empty row and the footer, one block of rows: text
    /// after a second empty row is the draft's (D39, an outside read: a draft that starts with new lines read
    /// as empty, and so did a row set in that starts with a mark, such as a pager's "  >").
    static func shownEmpty(kind: HarnessKind, screen: PaneScreen, columns: Int? = nil) -> Bool {
        if kind == .claude, screen.dimHintAtCursor, let cursor = screen.cursorLine,
           look(kind: kind, lines: screen.lines, cursorLine: cursor, alternate: screen.alternate) != nil {
            return true
        }
        return shownEmpty(kind: kind, screen: screen.lines.joined(separator: "\n"), columns: columns)
    }

    public static func shownEmpty(kind: HarnessKind, screen: String, columns: Int? = nil) -> Bool {
        if kind == .pi {
            let rows = screen.split(separator: "\n", omittingEmptySubsequences: false).suffix(footRows)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard let last = rows.lastIndex(where: isRuledLine), last >= 2, rows.count - last <= footerRows + 1,
                  isRuledLine(rows[last - 2]), rows[last - 1].isEmpty else { return false }
            return !rows.suffix(from: last + 1).contains(where: hasKeyHint)
        }
        guard let rule = rule(for: kind) else { return false }
        let blank = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{a0}"))
        var lines = screen.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: blank.union(.newlines)).isEmpty { lines.removeLast() }
        let foot: [(text: String, setIn: Bool)] = lines.suffix(footRows).map { line in
            (line.trimmingCharacters(in: blank.union(.newlines)), line.unicodeScalars.first.map(blank.contains) ?? false)
        }
        // The lowest one: past prompts in the transcript above can start with the same mark.
        guard let at = foot.indices.last(where: { i in !foot[i].setIn && rule.marks.contains { foot[i].text.hasPrefix($0) } }),
              let mark = rule.marks.first(where: { foot[at].text.hasPrefix($0) }) else { return false }
        let rest = String(foot[at].text.dropFirst(mark.count)).trimmingCharacters(in: blank)
        // Codex draws a hint at the right edge of the same row when a usage limit is near ("4 on 17 Nov ·
        // /status"). A placeholder is only drawn in an empty composer, so one followed by the harness's own
        // padding is still empty; a single space and more words is the owner's text.
        guard rule.empty(rest) else { return false }
        switch kind {
        case .claude, .agy:
            return at > 0 && isRuledLine(foot[at - 1].text) && at + 1 < foot.count && isRuledLine(foot[at + 1].text)
        case .codex:
            if at > 0, !foot[at - 1].text.isEmpty {
                guard let columns, isRuledLine(foot[at - 1].text) else { return false }
                return look(kind: kind, lines: lines, cursorLine: nil, columns: columns) != nil
            }
            guard at + 1 < foot.count else { return true }
            guard foot[at + 1].text.isEmpty else { return false }
            let under = foot[(at + 1)...].map(\.text)
            guard let first = under.firstIndex(where: { !$0.isEmpty }) else { return true }
            return !under[first...].contains(where: \.isEmpty)
        case .deshi:
            return look(kind: kind, lines: lines, cursorLine: nil)?.composer.isEmpty == true
        case .pi, .runner, .shell:
            return false
        }
    }
}
