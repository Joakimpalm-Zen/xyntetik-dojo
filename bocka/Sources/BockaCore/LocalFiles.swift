import Foundation

/// Whether a file's bytes are on this machine, and a way to ask for them.
///
/// A store kept in a cloud folder (OneDrive, iCloud Drive) can hold placeholders: files whose bytes
/// stay in the cloud until something reads them. Reading one blocks inside the kernel until the
/// provider delivers it, with no timeout, so a single placeholder used to hang every load: the app
/// did not start and every command waited for good (seen with the OneDrive app closed).
public protocol FileAvailability {
    /// True when reading the file will not wait on a cloud provider.
    func isLocal(_ url: URL) -> Bool
    /// Asks the provider to bring the file's bytes to this machine. Returns at once.
    func requestDownload(_ url: URL) throws
    /// The same as `isLocal`, for a file the caller has looked at already (`info`, nil when stat failed).
    func isLocal(path: String, given info: stat?) -> Bool
}

extension FileAvailability {
    public func isLocal(path: String, given info: stat?) -> Bool { isLocal(URL(fileURLWithPath: path)) }
}

/// The system's view: a file outside any cloud folder is local; a cloud file is local once its
/// bytes are downloaded (the current version, or an older one, which reads without waiting).
public struct SystemFileAvailability: FileAvailability {
    public init() {}

    public func isLocal(_ url: URL) -> Bool {
        #if os(macOS)
        // A plain stat says whether the file is a placeholder (SF_DATALESS) without asking the
        // provider; asking about every file costs about a second on a 500-file store. Only a
        // placeholder, or a file stat cannot read, goes to the provider.
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 { return true }
        guard let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
              let status = values.ubiquitousItemDownloadingStatus else { return true }
        return status == .current || status == .downloaded
        #else
        return true
        #endif
    }

    /// A file whose stat shows no placeholder is local, with no further call; the rest are asked as above.
    public func isLocal(path: String, given info: stat?) -> Bool {
        #if os(macOS)
        if let info, info.st_flags & UInt32(SF_DATALESS) == 0 { return true }
        return isLocal(URL(fileURLWithPath: path))
        #else
        return true
        #endif
    }

    public func requestDownload(_ url: URL) throws {
        #if os(macOS)
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
        #endif
    }
}

/// Brings a store's files to this machine before anything reads them.
public enum LocalFiles {
    /// How long a load waits for the cloud. BOCKA_FETCH_WAIT (seconds) overrides it.
    public static var defaultWait: TimeInterval {
        if let text = ProcessInfo.processInfo.environment["BOCKA_FETCH_WAIT"], let seconds = TimeInterval(text), seconds >= 0 {
            return seconds
        }
        return 20
    }

    /// Asks for every file that is not local, then waits up to `wait` for them to arrive. Returns
    /// the files still in the cloud, which the caller must not read. Local files cost one status
    /// check each and no request.
    public static func ensure(_ urls: [URL], availability: FileAvailability, wait: TimeInterval,
                              poll: TimeInterval = 0.2,
                              sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                              now: () -> Date = Date.init) -> Set<URL> {
        var missing = urls.filter { !availability.isLocal($0) }
        guard !missing.isEmpty else { return [] }
        for url in missing { try? availability.requestDownload(url) }
        let deadline = now().addingTimeInterval(wait)
        while !missing.isEmpty && now() < deadline {
            sleep(poll)
            missing = missing.filter { !availability.isLocal($0) }
        }
        return Set(missing)
    }
}
