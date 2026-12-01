#if !canImport(Network)
import Foundation
import Glibc
import Testing
@testable import XHSCore

/// D73 (F8): on Linux, when file descriptors run out, `Glibc.accept` fails with EMFILE while the pending
/// connection stays in the listen queue and the listening socket stays readable. Returning without pausing
/// the read source makes the handler spin on the main queue and starve the window.
@Suite struct D73AcceptBackoffTests {
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + sys
    }

    /// Lowers the soft descriptor limit of this (isolated exit-test) process and opens `/dev/null` until
    /// EMFILE, returning the filler descriptors so the caller can release them later.
    private static func exhaustDescriptors() -> [Int32]? {
        let probe = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard probe >= 0 else { return nil }
        close(probe)

        var limit = rlimit()
        guard getrlimit(Int32(RLIMIT_NOFILE.rawValue), &limit) == 0 else { return nil }
        let target = rlim_t(probe + 32)
        if limit.rlim_cur > target {
            limit.rlim_cur = target
            guard setrlimit(Int32(RLIMIT_NOFILE.rawValue), &limit) == 0 else { return nil }
        }

        var fillers: [Int32] = []
        while true {
            let fd = open("/dev/null", O_RDONLY | O_CLOEXEC)
            if fd >= 0 {
                fillers.append(fd)
            } else if errno == EMFILE {
                return fillers
            } else {
                for f in fillers { close(f) }
                return nil
            }
        }
    }

    private static func connectLoopback(_ fd: Int32, port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    /// Real descriptor exhaustion in an isolated child process: the listening socket stays readable while
    /// `accept` gets EMFILE. The main queue must not spin or starve, and once descriptors free up the
    /// waiting client must be accepted and answered.
    @Test func descriptorExhaustionDoesNotSpinMainQueueAndRecovers() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            // Fail fast if a tight accept spin starves DispatchQueue.main.
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 10.0)
                fputs("D73 watchdog: main queue starved or hung during EMFILE\n", stderr)
                _exit(2)
            }

            let outcome: Int32 = await withCheckedContinuation { done in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let server = try? BusServer(port: 0, handler: { _, _, _ in (200, Data(#"{"ok":true}"#.utf8)) }) else {
                            fputs("failed to create BusServer\n", stderr)
                            done.resume(returning: 3)
                            return
                        }
                        server.start { error in
                            guard error == nil, let port = server.port else {
                                fputs("failed to start BusServer: \(String(describing: error))\n", stderr)
                                done.resume(returning: 4)
                                return
                            }
                            // Warm up libdispatch's lazy CLOCK_MONOTONIC timerfd before exhausting descriptors,
                            // matching a running app (and BusServer after its first connection). Otherwise
                            // timerfd_create fails with EMFILE and asyncAfter timers never fire.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) {
                                MainActor.assumeIsolated {
                                    // Pre-open the client socket before exhausting descriptors so connect() allocates none.
                                    let client = socket(AF_INET, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
                                    guard client >= 0 else { done.resume(returning: 5); return }
                                    guard var fillers = Self.exhaustDescriptors() else {
                                        fputs("failed to stage EMFILE\n", stderr)
                                        done.resume(returning: 6)
                                        return
                                    }
                                    guard Self.connectLoopback(client, port: port) else {
                                        fputs("connect failed: \(errno)\n", stderr)
                                        done.resume(returning: 7)
                                        return
                                    }
                                    let req = Array("GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
                                    _ = req.withUnsafeBytes { send(client, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }

                                    // Let EMFILE persist for 0.35s and measure both CPU burn and main-queue responsiveness.
                                    let startCPU = Self.cpuSeconds()
                                    let startWall = Date()
                                    var ticks = 0
                                    for i in 1...5 {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) {
                                            MainActor.assumeIsolated { ticks += 1 }
                                        }
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                        MainActor.assumeIsolated {
                                            let cpu = Self.cpuSeconds() - startCPU
                                            let wall = Date().timeIntervalSince(startWall)
                                            // Release descriptors so the server can recover and accept the waiting client.
                                            for fd in fillers { close(fd) }
                                            fillers.removeAll()

                                            if ticks < 5 {
                                                fputs("main queue starved during EMFILE (ticks=\(ticks))\n", stderr)
                                                server.stop()
                                                done.resume(returning: 10)
                                                return
                                            }
                                            if cpu > 0.10 {
                                                fputs("accept loop spun during EMFILE (cpu=\(cpu)s in wall=\(wall)s)\n", stderr)
                                                server.stop()
                                                done.resume(returning: 11)
                                                return
                                            }

                                            // Verify the waiting client is now accepted and answered.
                                            Thread.detachNewThread {
                                                var tv = timeval(tv_sec: 2, tv_usec: 0)
                                                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                                                var all = [UInt8]()
                                                var chunk = [UInt8](repeating: 0, count: 4096)
                                                while true {
                                                    let n = read(client, &chunk, chunk.count)
                                                    if n > 0 { all.append(contentsOf: chunk[0..<n]); continue }
                                                    break
                                                }
                                                close(client)
                                                let text = String(decoding: all, as: UTF8.self)
                                                DispatchQueue.main.async {
                                                    MainActor.assumeIsolated {
                                                        server.stop()
                                                        if text.hasPrefix("HTTP/1.1 200"), text.hasSuffix(#"{"ok":true}"#) {
                                                            done.resume(returning: 0)
                                                        } else {
                                                            fputs("server did not recover after EMFILE: \(text.debugDescription)\n", stderr)
                                                            done.resume(returning: 12)
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            exit(outcome)
        }
        if let err = result?.standardErrorContent, !err.isEmpty {
            let text = String(decoding: err, as: UTF8.self)
            #expect(text.isEmpty, "child stderr: \(text)")
        }
    }

    /// Stopping the server while its listening source is paused for EMFILE backoff must resume-before-cancel
    /// cleanly and ignore the backoff timer when it fires later.
    @Test func stoppingWhileAcceptIsPausedDoesNotCrash() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 10.0)
                fputs("D73 stop watchdog fired\n", stderr)
                _exit(2)
            }

            let outcome: Int32 = await withCheckedContinuation { done in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let server = try? BusServer(port: 0, handler: { _, _, _ in (200, Data()) }) else { done.resume(returning: 3); return }
                        server.start { error in
                            guard error == nil, let port = server.port else { done.resume(returning: 4); return }
                            // Warm up libdispatch's lazy CLOCK_MONOTONIC timerfd before exhausting descriptors.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) {
                                MainActor.assumeIsolated {
                                    let client = socket(AF_INET, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
                                    guard client >= 0, let fillers = Self.exhaustDescriptors(), Self.connectLoopback(client, port: port) else {
                                        done.resume(returning: 5)
                                        return
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                        MainActor.assumeIsolated {
                                            server.stop()
                                            close(client)
                                            for fd in fillers { close(fd) }
                                            // Wait past the backoff timer to confirm firing after stop is harmless.
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                                done.resume(returning: 0)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            exit(outcome)
        }
        if let err = result?.standardErrorContent, !err.isEmpty {
            let text = String(decoding: err, as: UTF8.self)
            #expect(text.isEmpty, "child stderr: \(text)")
        }
    }
}
#endif
