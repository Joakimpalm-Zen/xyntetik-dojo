import AppKit

/// `--shot <file.png>`: writes a picture of the window's content and quits, so the layout can be
/// checked without a person at the screen and without the Screen Recording permission.
enum Shot {
    static func armIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard let flag = arguments.firstIndex(of: "--shot"), flag + 1 < arguments.count else { return }
        let path = arguments[flag + 1]
        // Screenshot-only sizing makes narrow and wide layouts reproducible without
        // changing the owner's saved window frame or opening a normal window.
        if let flag = arguments.firstIndex(of: "--shot-size"), flag + 1 < arguments.count {
            let parts = arguments[flag + 1].split(separator: "x")
            guard parts.count == 2, let width = Double(parts[0]), let height = Double(parts[1]),
                  width.isFinite, height.isFinite, width > 0, height > 0 else {
                print("shot failed: --shot-size needs WIDTHxHEIGHT")
                exit(1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSApp.windows.first { $0.contentView != nil && $0.isVisible }?
                    .setContentSize(NSSize(width: width, height: height))
            }
        }
        // Long enough for the window to open, the store to load and the outline to scroll to --select.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let written = write(path, of: NSApp.windows.first { $0.contentView != nil && $0.isVisible })
            print(written ? "shot: \(path)" : "shot failed: no window for \(path)")
            exit(written ? 0 : 1)
        }
    }

    static func write(_ path: String, of window: NSWindow?) -> Bool {
        // The frame view, so the toolbar and the search field are in the picture too.
        guard let view = window?.contentView?.superview ?? window?.contentView,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: URL(fileURLWithPath: path))) != nil
    }
}
