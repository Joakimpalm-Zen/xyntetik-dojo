import Foundation
import Testing
@testable import XHSCore

/// D72: what the terminal itself sends the program is not the owner typing. Each sequence here was read
/// off SwiftTerm's terminal (the Mac pane's) with Claude Code 2 in it, on 2026-11-28.
@Suite struct D72OwnerInputTests {
    private func key(_ text: String) -> Bus.OwnerKey { OwnerInput.key(Array(text.utf8)[...]) }
    private func key(_ bytes: [UInt8]) -> Bus.OwnerKey { OwnerInput.key(bytes[...]) }

    /// Claude Code asks at its start whether the terminal draws pictures (the kitty graphics query), and the
    /// terminal answers in an APC string. Read as text, a pane that nobody typed in held its messages.
    @Test func theTerminalsAnswerToTheGraphicsQueryIsAReply() {
        #expect(key("\u{1b}_Gi=31;OK\u{1b}\\") == .reply)
    }

    /// The two other string forms a terminal can answer in, a privacy message and a start of string, are no
    /// more a key than an APC is.
    @Test func theOtherStringAnswersAreRepliesToo() {
        #expect(key("\u{1b}^status\u{1b}\\") == .reply)
        #expect(key("\u{1b}Xstatus\u{1b}\\") == .reply)
    }

    /// A press in the legacy mouse form is CSI M and three bytes, the last the row plus 32. On row 33 that
    /// byte is "A" and on row 34 "B", which read as Up and Down: a click there recalled no prompt.
    @Test func aLegacyMousePressOnRow33Or34IsAClickNotHistory() {
        for row in [33, 34] {
            let press: [UInt8] = [0x1B, 0x5B, 0x4D, 32, 32 + 20, UInt8(32 + row)]
            let release: [UInt8] = [0x1B, 0x5B, 0x4D, 32 + 3, 32 + 20, UInt8(32 + row)]
            #expect(key(press) == .other, "press on row \(row)")
            #expect(key(release) == .other, "release on row \(row)")
        }
    }

    /// The same report's last byte, or its last two, can also be the end of one of the terminal's answers:
    /// "I" on row 41, "O" on 47, "R" on 50, "c" on 67, "n" on 78, and "$y" in column 4 of row 89. Read as an
    /// answer, the click was no act of the owner's at all, and the bus did not wait for them.
    @Test func aLegacyMouseReportIsNeverReadAsAnAnswer() {
        for (column, row) in [(20, 41), (20, 47), (20, 50), (20, 67), (20, 78), (4, 89)] {
            let at = [UInt8(32 + column), UInt8(32 + row)]
            #expect(key([0x1B, 0x5B, 0x4D, 32] + at) == .other, "press on row \(row)")
            #expect(key([0x1B, 0x5B, 0x4D, 32 + 3] + at) == .other, "release on row \(row)")
            #expect(key([0x1B, 0x5B, 0x4D, 32 + 32 + 3] + at) == .pointer, "motion on row \(row)")
            #expect(key([0x1B, 0x5B, 0x4D, 32 + 64] + at) == .pointer, "wheel on row \(row)")
        }
    }

    /// A string answer is known by its terminator and by having something in it. The same start with no
    /// end is whatever it was before: text.
    @Test func aStringAnswerNeedsItsTerminatorAndAPayload() {
        for start in ["\u{1b}_", "\u{1b}^", "\u{1b}X"] {
            #expect(key(start + "Gi=31;OK\u{7}") == .reply, "ended by BEL")
            #expect(key(start + "Gi=31;OK") == .text, "not ended")
            #expect(key(start + "\u{1b}\\") == .text, "empty, ended by ST")
            #expect(key(start + "\u{7}") == .text, "empty, ended by BEL")
        }
    }

    /// MUST KEEP: what the owner's own keys do.
    @Test func theOwnersKeysReadAsBefore() {
        #expect(key("\u{1b}[A") == .history)
        #expect(key("\u{1b}[B") == .history)
        #expect(key("\u{1b}OA") == .history)
        #expect(key("\u{1b}[1;2A") == .history)
        #expect(key("a") == .text)
        #expect(key("\u{1b}b") == .text)                       // Alt-b: may insert text
        for chord in ["\u{1b}_", "\u{1b}^", "\u{1b}X"] { #expect(key(chord) == .text, "Alt and a character") }
        #expect(key("\u{1b}[200~pasted\u{1b}[201~") == .text)
        #expect(key([0x0D]) == .submit)
        #expect(key([0x03]) == .clear)
        #expect(key("\u{1b}[<0;21;34M") == .other)             // an SGR press: the owner acting in the pane
        #expect(key("\u{1b}[<35;21;34M") == .pointer)
        #expect(key("\u{1b}[<64;21;34M") == .pointer)
        #expect(key("\u{1b}[I") == .reply)
        #expect(key("\u{1b}[6;16;10t") == .reply)
        #expect(key("\u{1b}[?65;4;1;2;6;21;22;17;28c") == .reply)
    }
}
