import Foundation

/// Puts the shim and the pi extension in ~/.dojo and runs "dojo install" (the dojo command and the Codex entries).
public enum ToolInstall {
    static let files = ["dojo-mcp.py", "dojo-pi.ts"]

    /// Contents/Resources/tools in the app bundle, or tools/ in the source tree for `swift run`.
    static func sourceDirectory() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("tools"),
           fm.fileExists(atPath: bundled.appendingPathComponent("dojo-mcp.py").path) {
            return bundled
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tools")
        return fm.fileExists(atPath: source.appendingPathComponent("dojo-mcp.py").path) ? source : nil
    }

    /// Puts the tools in ~/.dojo, which is quick, and what the app reads next comes from there. Returns a
    /// problem to show, or nil. "dojo install" comes after, off the main thread (`install`).
    public static func copy() -> String? {
        let fm = FileManager.default
        guard let source = sourceDirectory() else { return "The dojo tools were not found in the app bundle." }
        let target = fm.homeDirectoryForCurrentUser.appendingPathComponent(".dojo")
        let moved = moveOldHome(to: target)
        do {
            var controller: URL?
            if let app = RunnerControl.ownProgram(), case .success(let file)? = RunnerControl.helper(beside: app) {
                controller = file
            }
            try place(from: source, to: target, controller: controller)
            return moved
        } catch {
            return "Could not install the dojo tools in ~/.dojo: \(error.localizedDescription)"
        }
    }

    /// Puts the tools from the bundle folder in the state folder. Each is copied beside its place first and
    /// renamed over it once all are there: a copy that fails (a full disk, a damaged bundle) leaves every tool
    /// as it was, and a tool is the old one or the new one at every moment, never absent. D58: each was removed
    /// and then copied before, so a failure left no shim, and with it no hooks and no dojo command.
    static func place(from source: URL, to target: URL, controller: URL? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(target.path, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFDIR,
              chmod(target.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let staged = files.map { target.appendingPathComponent(".\($0).installing") }
        defer { for stage in staged { try? fm.removeItem(at: stage) } }
        for (file, stage) in zip(files, staged) {
            try? fm.removeItem(at: stage)  // one left by a start that was killed
            try fm.copyItem(at: source.appendingPathComponent(file), to: stage)
        }
        for (file, stage) in zip(files, staged) {
            guard rename(stage.path, target.appendingPathComponent(file).path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        // A copy in the home folder loses the app's location. Keep the executable in the bundle.
        let marker = target.appendingPathComponent("runner-program")
        if let controller {
            let temp = target.appendingPathComponent(".runner-\(UUID().uuidString)")
            try Data(controller.path.utf8).write(to: temp, options: .withoutOverwriting)
            defer { try? fm.removeItem(at: temp) }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            guard rename(temp.path, marker.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else if unlink(marker.path) != 0 && errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    /// Runs "dojo install" (the dojo command, the Codex entries, the agy plugin) off the main thread, and
    /// calls `done` on the main queue with a problem to show, or nil. D39, an outside read: it ran on the main
    /// thread before the bus started, and it waits up to 60 seconds for `agy plugin install`, so an agy that
    /// did not answer held the app's start that long. Its stdin is /dev/null: nothing it runs reads the
    /// terminal Dojo may have been started from (D38 found a shell stopped on one).
    public static func install(script: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dojo/dojo-mcp.py"),
                        done: @escaping @Sendable (String?) -> Void) {
        Task.detached {
            let result = await Launcher.invoke(helper: URL(fileURLWithPath: "/usr/bin/env"),
                                               words: ["python3", script.path, "install"],
                                               timeout: 75, answerMax: 1024 * 1024)
            let problem: String?
            if case .response(_, 0) = result { problem = nil }
            else { problem = "Dojo install failed. Run python3 ~/.dojo/dojo-mcp.py install" }
            await MainActor.run { done(problem) }
        }
    }

    /// The folder was ~/.xhs until 2026-10-29: hosts, folders and Runner's files move over once. When
    /// ~/.dojo already exists (a smoke run made it), the two are merged: what is missing on the new side
    /// moves, folder by folder; a file that exists on both sides stays where it was, and ~/.xhs is
    /// removed only when nothing is left in it. Returns a problem to show, or nil; nothing here stops
    /// the install.
    static func moveOldHome(to target: URL) -> String? {
        let fm = FileManager.default
        let old = fm.homeDirectoryForCurrentUser.appendingPathComponent(".xhs")
        guard fm.fileExists(atPath: old.path) else { return nil }
        let stale = ["xhs-mcp.py", "xhs-pi.ts", "bin/xhs"]
        do {
            for name in stale { try? fm.removeItem(at: old.appendingPathComponent(name)) }
            if !fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: old, to: target)
                return nil
            }
            try merge(from: old, into: target)
            if try fm.contentsOfDirectory(atPath: old.path).isEmpty {
                try fm.removeItem(at: old)
                return nil
            }
            return "~/.xhs still holds files that ~/.dojo has too; the ones in ~/.dojo were kept. Merge or delete ~/.xhs by hand."
        } catch {
            return "~/.xhs could not be moved to ~/.dojo: \(error.localizedDescription). Move what you want by hand."
        }
    }

    /// Moves every entry of `from` that `into` lacks; descends into folders both have; leaves files both have.
    private static func merge(from: URL, into: URL) throws {
        let fm = FileManager.default
        for entry in try fm.contentsOfDirectory(atPath: from.path) {
            let source = from.appendingPathComponent(entry), destination = into.appendingPathComponent(entry)
            var sourceIsDir: ObjCBool = false, destinationIsDir: ObjCBool = false
            fm.fileExists(atPath: source.path, isDirectory: &sourceIsDir)
            if !fm.fileExists(atPath: destination.path, isDirectory: &destinationIsDir) {
                try fm.moveItem(at: source, to: destination)
            } else if sourceIsDir.boolValue, destinationIsDir.boolValue {
                try merge(from: source, into: destination)
                if try fm.contentsOfDirectory(atPath: source.path).isEmpty { try fm.removeItem(at: source) }
            }
        }
    }
}
