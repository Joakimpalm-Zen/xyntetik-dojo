import Foundation
import Testing
@testable import BockaCore

/// Pictures in an item, in a folder beside the item's file, named by a line of its body.
@Suite struct PicturesTests {
    /// A PNG's first bytes; the kind is read from them and nothing decodes the rest.
    static let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: 7, count: 64)

    private func scratch() throws -> (URL, Mutator) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-pictures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try StoreFolder.create(at: dir, name: "Pictures")
        var m = try testMutator(dir: dir, actor: "worker", today: { "2026-11-10" })
        try m.createProject("T", title: "Test")
        try m.create(parent: "T", title: "One")
        return (dir, m)
    }

    @Test func aLineNamesAPictureOnlyWhenItIsTheWholeLine() {
        #expect(Pictures.line("![The sheet](B7/2026-11-10-1-the-sheet.png)") == Pictures.Line(caption: "The sheet", owner: "B7", file: "2026-11-10-1-the-sheet.png"))
        #expect(Pictures.line("  ![x](R5.5/a.png)  ")?.owner == "R5.5")
        #expect(Pictures.line("see ![x](B7/a.png)") == nil)
        #expect(Pictures.line("![x](a.png)") == nil)
        #expect(Pictures.line("![x](B7/sub/a.png)") == nil)
        #expect(Pictures.line("![x](B7/.hidden.png)") == nil)
        #expect(Pictures.line("![x](not an id/a.png)") == nil)
        #expect(Pictures.lines(in: "text\n![a](T1/1.png)\nmore\n![b](T1/2.png)\n").map(\.file) == ["1.png", "2.png"])
    }

    @Test func theKindIsReadFromTheFirstBytes() {
        #expect(Pictures.kind(of: Self.png) == .png)
        #expect(Pictures.kind(of: [0xFF, 0xD8, 0xFF, 0xE0]) == .jpg)
        #expect(Pictures.kind(of: Array("GIF89a....".utf8)) == .gif)
        #expect(Pictures.kind(of: Array("RIFF\0\0\0\0WEBPVP8 ".utf8)) == .webp)
        #expect(Pictures.kind(of: Array("\0\0\0\u{18}ftypheic\0\0\0\0".utf8)) == .heic)
        #expect(Pictures.kind(of: Array("<svg xmlns=".utf8)) == nil)
        #expect(Pictures.kind(of: []) == nil)
    }

    @Test func aNameIsTheDateANumberAndTheCaptionNeverUsedTwice() {
        #expect(Pictures.slug("B6 sheet: seven variants!") == "b6-sheet-seven-variants")
        #expect(Pictures.slug("???") == "picture")
        #expect(Pictures.slug(String(repeating: "word ", count: 20)).count <= 40)
        #expect(Pictures.fileName(date: "2026-11-10", caption: "A", kind: .png, existing: []) == "2026-11-10-1-a.png")
        let used = ["2026-11-10-1-a.png", "2026-11-10-3-b.jpg", "2026-11-09-7-c.png"]
        #expect(Pictures.fileName(date: "2026-11-10", caption: "D", kind: .jpg, existing: used) == "2026-11-10-4-d.jpg")
    }

    @Test func attachingCopiesThePictureAndNamesItInTheBody() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try m.attachPicture("T1", bytes: Self.png, caption: "The looks sheet")
        let file = "2026-11-10-1-the-looks-sheet.png"
        let written = FileManager.default.contents(atPath: dir.appendingPathComponent("items/T/T1/\(file)").path)
        #expect(written.map { [UInt8]($0) } == Self.png)
        #expect(m.store.item("T1")?.pictures == [Pictures.Line(caption: "The looks sheet", owner: "T1", file: file)])
        #expect(m.store.item("T1")?.body.hasSuffix("![The looks sheet](T1/\(file))\n") == true)
        #expect(set.operation == "attach")
        // the log: the path, caption, size and sha256, never the bytes
        let fields = Dictionary(uniqueKeysWithValues: set.logged.map { ($0.field, $0.after) })
        #expect(fields["image"] == .text("T1/\(file)"))
        #expect(fields["image_caption"] == .text("The looks sheet"))
        #expect(fields["image_bytes"] == .text(String(Self.png.count)))
        #expect(fields["image_sha256"] == .text(sha256Hex(Self.png)))
        let logDir = dir.appendingPathComponent(ChangeLog.folder)
        let log = try FileManager.default.contentsOfDirectory(atPath: logDir.path)
            .map { try String(contentsOf: logDir.appendingPathComponent($0), encoding: .utf8) }.joined()
        #expect(log.contains("image_sha256"))
        #expect(!log.contains("\u{89}PNG"))
        // undo takes the picture and the line out together; redo puts both back
        try m.undo(set)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/T/T1/\(file)").path))
        #expect(m.store.item("T1")?.pictures.isEmpty == true)
        try m.redo(set)
        #expect(m.store.item("T1")?.pictures.count == 1)
    }

    @Test func attachRefusesWhatIsNotAPictureTooLargeOrUncaptioned() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: MutationError.self) { try m.attachPicture("T1", bytes: Array("hello".utf8), caption: "text") }
        #expect(throws: MutationError.self) { try m.attachPicture("T1", bytes: Self.png + Array(repeating: 0, count: Pictures.maxBytes), caption: "big") }
        #expect(throws: MutationError.self) { try m.attachPicture("T1", bytes: Self.png, caption: "  ") }
        #expect(throws: MutationError.self) { try m.attachPicture("T1", bytes: Self.png, caption: "a ] b") }
        #expect(throws: MutationError.self) { try m.attachPicture("T1", bytes: Self.png, caption: "two\nlines") }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/T/T1").path))
    }

    @Test func detachMovesThePictureAsideAndTakesTheLineOut() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.edit("T1", ItemEdit(bodyAddition: "Some text."))
        try m.attachPicture("T1", bytes: Self.png, caption: "First")
        let file = try #require(m.store.item("T1")?.pictures.first?.file)
        let set = try m.detachPicture("T1", file: file)
        #expect(m.store.item("T1")?.body == "Some text.\n")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/T/T1/\(file)").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/T/T1/removed/\(file)").path))
        try m.undo(set)
        #expect(m.store.item("T1")?.pictures.map(\.file) == [file])
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/T/T1/\(file)").path))
        #expect(throws: MutationError.self) { try m.detachPicture("T1", file: "nope.png") }
        // the removed one still counts: the next picture takes the next number
        try m.redo(set)
        try m.attachPicture("T1", bytes: Self.png, caption: "Second")
        #expect(m.store.item("T1")?.pictures.first?.file == "2026-11-10-2-second.png")
    }

    /// The owner's test: a plan with pictures loads as before. The loader skips the picture folder (as every
    /// older build's does), lists it without reading, and the cloud fetch list holds no picture.
    @Test func aPlanWithPicturesLoadsAndNeverReadsAPicture() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.attachPicture("T1", bytes: Self.png, caption: "A")
        let store = try Store.load(dir)
        #expect(store.loadErrors.isEmpty)
        #expect(store.conflictCopies.isEmpty)
        #expect(store.items.count == 2)
        #expect(store.pictureFolders == ["items/T/T1": ["2026-11-10-1-a.png"]])
        #expect(!Store.storeFiles(dir).contains { $0.path.hasSuffix(".png") })
        #expect(store.check().warnings.isEmpty && store.check().errors.isEmpty)
    }

    /// The owner's test: check reports a body line whose file is missing, and a file no line names.
    @Test func checkReportsAMissingPictureAndAFileNoLineNames() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.attachPicture("T1", bytes: Self.png, caption: "A")
        let folder = dir.appendingPathComponent("items/T/T1")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("2026-11-10-1-a.png"), to: folder.appendingPathComponent("2026-11-10-1-a (conflict).png"))
        let warnings = try Store.load(dir).check().warnings
        #expect(warnings.contains("T1: picture T1/2026-11-10-1-a.png is named in the text and missing from items/T/T1/"))
        #expect(warnings.contains { $0.hasPrefix("items/T/T1/2026-11-10-1-a (conflict).png: no line of T1 names it") })
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items/T/T9"), withIntermediateDirectories: true)
        #expect(try Store.load(dir).check().warnings.contains("items/T/T9/: a picture folder for T9, which is not in the plan"))
    }
}
