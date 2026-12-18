#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import BockaCore

@Suite struct ConcurrentMutationTests {
    @Test func successfulProcessesNeverLoseEachOthersFields() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        var mutator = try testMutator(dir: dir)
        try mutator.createProject("R", title: "Project")
        let id = try #require(mutator.create(parent: "R", title: "Task").createdID)
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        func start(_ field: String) throws -> Process {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["set", id, field, "--dir", dir.path]
            process.environment = ProcessInfo.processInfo.environment.merging(
                ["BOCKA_LOCK_DIR": dir.appendingPathComponent(".test-locks").path,
                 "BOCKA_CACHE_DIR": dir.appendingPathComponent(".test-cache").path]) { _, new in new }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        for n in 0..<30 {
            try mutator.reload()
            try mutator.setHold(id, nil)
            try mutator.edit(id, ItemEdit(title: "base"))
            let a = try start("hold=reason\(n)")
            let b = try start("title=title\(n)")
            a.waitUntilExit()
            b.waitUntilExit()
            let loaded = try #require(Store.load(dir).item(id))
            #expect(a.terminationStatus != 0 || loaded.hold == "reason\(n)")
            #expect(b.terminationStatus != 0 || loaded.title == "title\(n)")
        }
    }
}

extension ConcurrentMutationTests {
    @Test func lockWaitIsBoundedAndReleasedWithItsHolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        let locks = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-locks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: locks) }
        var held: StoreWriteLock? = try StoreWriteLock(dir: dir, lockDirectory: locks)
        #expect(held != nil)
        #expect(throws: MutationError.self) { _ = try StoreWriteLock(dir: dir, lockDirectory: locks, timeout: 0.02) }
        held = nil
        _ = try StoreWriteLock(dir: dir, lockDirectory: locks, timeout: 0.02)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }
}

extension ConcurrentMutationTests {
    @Test func commandLineLockDirectoryOverrideUsesOnlyTheScratchFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items/R"), withIntermediateDirectories: true)
        let item = Item(id: "R1", title: "Task", kind: .segment, project: "R", parent: "R", rank: 10)
        try Data(item.rendered()).write(to: dir.appendingPathComponent("items/R/R1.md"))
        let locks = dir.appendingPathComponent("test-locks")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        process.arguments = ["set", "R1", "title=Changed", "--dir", dir.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["BOCKA_LOCK_DIR": locks.path,
                                                                           "BOCKA_CACHE_DIR": dir.appendingPathComponent("test-cache").path]) { _, new in new }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let canonical = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let expected = sha256Hex(Array(canonical.utf8)) + ".lock"
        #expect(try FileManager.default.contentsOfDirectory(atPath: locks.path) == [expected])
    }
}

extension ConcurrentMutationTests {
    @Test func killingTheLockHolderAllowsTheNextWriter() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        let locks = dir.appendingPathComponent(".test-locks")
        _ = try StoreWriteLock(dir: dir, lockDirectory: locks)
        let files = try FileManager.default.contentsOfDirectory(at: locks, includingPropertiesForKeys: nil)
        let path = try #require(files.first)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", """
        import fcntl, os, signal, sys
        fd = os.open(sys.argv[1], os.O_RDWR)
        fcntl.flock(fd, fcntl.LOCK_EX)
        os.write(1, b'ready\\n')
        signal.pause()
        """, path.path]
        let ready = Pipe()
        child.standardOutput = ready
        try child.run()
        try ready.fileHandleForWriting.close()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        try #require(ready.fileHandleForReading.read(upToCount: 6) == Data("ready\n".utf8))
        #expect(throws: MutationError.self) {
            _ = try StoreWriteLock(dir: dir, lockDirectory: locks, timeout: 0.02)
        }
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        #expect(child.terminationReason == .uncaughtSignal)
        var writer = try testMutator(dir: dir)
        try writer.createProject("R", title: "Project")
        #expect(writer.store.item("R") != nil)
    }
}

extension ConcurrentMutationTests {
    /// What the write lock is and is not: a lock in one machine's cache orders that machine's
    /// processes. A second lock folder, standing for a second machine that has the same plan folder
    /// mounted, takes its own lock while the first is held. So two machines never open one plan
    /// folder: the plan's host opens it, and another machine asks the host (`RemotePlan`).
    @Test func theWriteLockIsOneMachinesAndASecondMachineHasItsOwn() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-locks-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: caches)
        }
        try StoreFolder.create(at: dir)
        let held = try StoreWriteLock(dir: dir, lockDirectory: caches.appendingPathComponent("one"))
        #expect(throws: MutationError.self) {
            _ = try StoreWriteLock(dir: dir, lockDirectory: caches.appendingPathComponent("one"), timeout: 0.05)
        }
        _ = try StoreWriteLock(dir: dir, lockDirectory: caches.appendingPathComponent("two"), timeout: 0.05)
        withExtendedLifetime(held) {}
    }
}
