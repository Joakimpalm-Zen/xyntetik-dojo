#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A kernel-held lock outside the synced store. Process exit releases it, including after a crash.
final class StoreWriteLock {
    private let descriptor: Int32

    init(dir: URL, lockDirectory: URL? = nil, timeout: TimeInterval = 3) throws {
        let canonical = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let cache = lockDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XyntetikBocka/locks", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let path = cache.appendingPathComponent(sha256Hex(Array(canonical.utf8)) + ".lock")
        let fd = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MutationError.refused("cannot open the plan write lock: \(String(cString: strerror(errno)))") }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            if failure != EWOULDBLOCK && failure != EINTR {
                close(fd)
                throw MutationError.refused("cannot lock the plan: \(String(cString: strerror(failure)))")
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                close(fd)
                throw MutationError.refused("another process is writing this plan; try again")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        descriptor = fd
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
