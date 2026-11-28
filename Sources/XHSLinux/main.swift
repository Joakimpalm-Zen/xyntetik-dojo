import CDojoUI
import Foundation

// The Linux app: a GTK window on GLib's loop, with libdispatch's main queue run from that loop.
setlinebuf(stdout)
dojo_dispatch_attach()
let status = MainActor.assumeIsolated { LinuxModel().run() }
exit(status)
