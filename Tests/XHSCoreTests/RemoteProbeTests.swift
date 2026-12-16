import Foundation
import Testing
@testable import XHSCore

@Suite struct RemoteProbeTests {
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    /// Before a remote pane starts, its host's shell is asked for over ssh. On macOS `waitUntilExit` on another
    /// thread than `run()` misses the program's end now and then and never returns: the pane then never started.
    /// With a program that ends at once, the old way stopped after some tens to some thousands of them.
    @Test func everyProbeComesBack() async {
        let ended = Count(), probes = 3000
        let work = Task.detached {
            for _ in 0..<probes where !Task.isCancelled {
                _ = await Launcher.probeRemoteShell(host: "box", ssh: "/usr/bin/true")
                ended.add()
            }
        }
        var last = -1
        while ended.value < probes, ended.value != last {
            last = ended.value
            for _ in 0..<100 where ended.value < probes { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        work.cancel()
        #expect(ended.value == probes, "a probe did not come back within ten seconds, after \(ended.value) that did")
    }
}
