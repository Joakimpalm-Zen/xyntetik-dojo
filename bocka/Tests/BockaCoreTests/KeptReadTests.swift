#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import BockaCore

/// A read of the plan takes again what an earlier read kept of the files that did not change, and
/// reads the rest. What was kept is never trusted over the files: a write on an item shown from it still
/// refuses when the file on disk is not what was parsed.
@Suite struct KeptReadTests {
    /// A plan of `count` items under the project K, in a scratch folder of its own.
    private func plan(_ count: Int = 20) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-kept-\(UUID().uuidString)")
        try StoreFolder.create(at: dir, name: "Kept")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items/K"), withIntermediateDirectories: true)
        try write(Item(id: "K", title: "Bulk", kind: .project, project: "K", rank: 10), in: dir)
        for n in 1...count { try write(item(n), in: dir) }
        return dir
    }

    private func item(_ n: Int, title: String? = nil) -> Item {
        Item(id: "K\(n)", title: title ?? "Item \(n)", kind: .category, project: "K", parent: "K", rank: n * 10)
    }

    private func write(_ item: Item, in dir: URL) throws {
        try Data(try item.rendered()).write(to: file(item.id, in: dir))
    }

    private func file(_ id: String, in dir: URL) -> URL { dir.appendingPathComponent("items/K/\(id).md") }

    /// A read that begins a minute from now: every file the test just wrote counts as settled.
    private static let later: @Sendable () -> Int64 = { KeptRead.now() + 60 }

    private func same(_ a: Store, _ b: Store) {
        #expect(a.items == b.items)
        #expect(a.notes == b.notes)
        #expect(a.files == b.files)
        #expect(a.fileHashes == b.fileHashes)
        #expect(a.loadErrors == b.loadErrors)
    }

    @Test func aReadFromWhatWasKeptIsTheWholeRead() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let whole = try Store.load(dir, began: Self.later())
        #expect(whole.kept.count == 21)
        let again = try Store.load(dir, kept: whole.kept, began: Self.later())
        #expect(!again.keptChanged)
        same(again, whole)
    }

    /// Written again with its old size and its old modification time put back: the change time still moved,
    /// so the file is read again.
    @Test func aFileWrittenAgainWithItsOldTimeIsReadAgain() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try Store.load(dir, began: Self.later())
        let url = file("K3", in: dir)
        let modified = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        let size = try Data(contentsOf: url).count
        try write(item(3, title: "Item X"), in: dir)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url).count == size)
        let again = try Store.load(dir, kept: first.kept, began: Self.later())
        #expect(again.item("K3")?.title == "Item X")
        #expect(again.keptChanged)
        same(again, try Store.load(dir))
    }

    /// What was kept is used only for the very file it was read from. Here the kept bytes of K4 say
    /// something else, as a file put in its place with the same size and times would: with the file's own
    /// device and inode they are taken (so the test shows that they are used at all), with any other inode
    /// the file is read.
    @Test func anotherFileWithTheSameTimesIsReadAgain() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try Store.load(dir, began: Self.later())
        let path = "items/K/K4.md"
        var kept = first.kept
        var entry = try #require(kept.entries[path])
        let other = try item(4, title: "Item Y").rendered()
        #expect(other.count == entry.bytes.count)
        entry.bytes = other
        entry.hash = sha256Hex(other)
        entry.item = nil
        kept.entries[path] = entry
        #expect(try Store.load(dir, kept: kept, began: Self.later()).item("K4")?.title == "Item Y")
        entry.signature.inode &+= 1
        kept.entries[path] = entry
        let again = try Store.load(dir, kept: kept, began: Self.later())
        #expect(again.item("K4")?.title == "Item 4")
        #expect(again.fileHashes[path] == first.fileHashes[path])
    }

    /// A file written in the two seconds before the read is used and not kept: on a file system with coarse
    /// times a second write in the same tick would look unchanged.
    @Test func aFileWrittenJustNowIsNotKept() throws {
        let dir = try plan(3)
        defer { try? FileManager.default.removeItem(at: dir) }
        let read = try Store.load(dir, began: KeptRead.now())
        #expect(read.items.count == 4)
        #expect(read.kept.isEmpty)
    }

    @Test func aFileTakenAwayIsGoneAndANewOneIsRead() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try Store.load(dir, began: Self.later())
        try FileManager.default.removeItem(at: file("K5", in: dir))
        try write(item(21), in: dir)
        let again = try Store.load(dir, kept: first.kept, began: Self.later())
        #expect(again.item("K5") == nil && again.item("K21")?.title == "Item 21")
        #expect(again.kept.entries["items/K/K5.md"] == nil)
        same(again, try Store.load(dir))
    }

    /// The index of the command line, read back by a new process as it was written.
    @Test func theIndexIsReadBackAsItWasWritten() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.deletingLastPathComponent().appendingPathComponent("bocka-index-\(UUID().uuidString)/plan.index")
        defer { try? FileManager.default.removeItem(at: index.deletingLastPathComponent()) }
        let whole = try ReadKeeper(index: index, clock: Self.later).load(dir)
        let info = try FileManager.default.attributesOfItem(atPath: index.path)
        #expect((info[.posixPermissions] as? Int) == 0o600)
        let decoded = try #require(KeptRead.decoded([UInt8](try Data(contentsOf: index))))
        #expect(decoded.count == 21)
        let next = try ReadKeeper(index: index, clock: Self.later).load(dir)
        same(next, whole)
    }

    /// An index that is not whole, or that is another plan's, is not used: the plan is read whole. An entry
    /// whose bytes do not have its hash is left out and its file read.
    @Test func aDamagedOrForeignIndexIsNotUsed() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.deletingLastPathComponent().appendingPathComponent("bocka-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = folder.appendingPathComponent("plan.index")
        let whole = try ReadKeeper(index: index, clock: Self.later).load(dir)
        let good = [UInt8](try Data(contentsOf: index))
        #expect(KeptRead.decoded(Array(good.dropLast(7))) == nil)
        #expect(KeptRead.decoded(Array("bocka-read-index 2\n".utf8) + good.dropFirst(19)) == nil)
        for damaged in [Array(good.dropLast(7)), Array(good.prefix(40)), [UInt8](repeating: 0x41, count: 300), []] {
            try Data(damaged).write(to: index)
            same(try ReadKeeper(index: index, clock: Self.later).load(dir), whole)
        }
        // one entry's bytes changed under its hash: that entry is left out
        var kept = try #require(KeptRead.decoded(good))
        let path = "items/K/K7.md"
        kept.entries[path]!.bytes = try item(7, title: "Item Z").rendered()
        let bytes = kept.encoded()
        #expect(try #require(KeptRead.decoded(bytes)).entries[path] == nil)
        try Data(bytes).write(to: index)
        same(try ReadKeeper(index: index, clock: Self.later).load(dir), whole)
        // another plan in the same place: the folder's inode differs
        let other = try plan()
        defer { try? FileManager.default.removeItem(at: other) }
        try Data(good).write(to: index)
        let moved = dir.deletingLastPathComponent().appendingPathComponent("bocka-kept-moved-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: dir, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: other, to: dir)
        try write(item(2, title: "Item W"), in: dir)
        let foreign = try ReadKeeper(index: index, clock: Self.later).load(dir)
        #expect(foreign.item("K2")?.title == "Item W")
        same(foreign, try Store.load(dir))
    }

    /// The case no signature can see: what was kept differs from the file, and the file looks unchanged.
    /// The item shows what was kept, but a write on it refuses, the plan is read again whole and kept so,
    /// and the next write is made on the file as it is.
    @Test func aWriteOnWhatWasKeptStillRefusesAStaleFile() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.deletingLastPathComponent().appendingPathComponent("bocka-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = folder.appendingPathComponent("plan.index")
        _ = try ReadKeeper(index: index, clock: Self.later).load(dir)
        var kept = try #require(KeptRead.decoded([UInt8](try Data(contentsOf: index))))
        let path = "items/K/K6.md"
        let other = try item(6, title: "Item Q").rendered()
        kept.entries[path]!.bytes = other
        kept.entries[path]!.hash = sha256Hex(other)
        try Data(kept.encoded()).write(to: index)

        let keeper = ReadKeeper(index: index, clock: Self.later)
        var writer = try Mutator(dir: dir, actor: "other", lockDirectory: dir.appendingPathComponent(".test-locks"), keeper: keeper)
        #expect(writer.store.item("K6")?.title == "Item Q")
        #expect(throws: MutationError.changedOnDisk(path)) { try writer.setHold("K6", "checked") }
        #expect(writer.store.item("K6")?.title == "Item 6")
        #expect(KeptRead.decoded([UInt8](try Data(contentsOf: index)))?.entries[path]?.bytes != other)
        _ = try writer.setHold("K6", "checked")
        let written = try Store.load(dir)
        #expect(written.item("K6")?.title == "Item 6" && written.item("K6")?.hold == "checked")
    }

    /// The command line's index is in Bocka's cache folder, which BOCKA_CACHE_DIR moves, never in the plan.
    @Test func theCommandLinesIndexIsInTheCacheFolder() {
        let keeper = ReadKeeper.commandLine(for: URL(fileURLWithPath: "/plans/one"), environment: ["BOCKA_CACHE_DIR": "/scratch/cache"])
        let index = keeper.index?.path ?? ""
        #expect(index.hasPrefix("/scratch/cache/reads/") && index.hasSuffix(".index"))
        #expect(ReadKeeper.commandLine(for: URL(fileURLWithPath: "/plans/two"), environment: ["BOCKA_CACHE_DIR": "/scratch/cache"]).index?.path != index)
    }

    @Test func aCacheLengthCannotOverflowTheReader() {
        let header = KeptRead.magic + "/plan\n1 2\n1\n" + "one\t1\t1\t1\t1\t1\t1\t1\tbad\t\(Int.max)\n"
        #expect(KeptRead.decoded(Array(header.utf8)) == nil)
    }

    @Test func noPlanBytesGoThroughALinkOrIntoASharedCache() throws {
        let fm = FileManager.default
        let dir = try plan(3)
        defer { try? fm.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("private")
        let link = dir.appendingPathComponent("link")
        let file = folder.appendingPathComponent("one.index")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let inside = ReadKeeper.commandLine(for: dir, environment: ["BOCKA_CACHE_DIR": folder.path])
        #expect(inside.index == nil)
        let keeper = ReadKeeper(index: link.appendingPathComponent("one.index"), clock: Self.later)
        let whole = try Store.load(dir)
        same(try keeper.load(dir), whole)
        #expect(!fm.fileExists(atPath: file.path))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        same(try ReadKeeper(index: file, clock: Self.later).load(dir), whole)
        #expect(!fm.fileExists(atPath: file.path))
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let nested = folder.appendingPathComponent("other.index")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        ReadKeeper(index: nested).forget()
        #expect(fm.fileExists(atPath: nested.path))
    }

    @Test func theHashIsLowerCaseHex() {
        #expect(sha256Hex(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
