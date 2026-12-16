import AppKit
import BockaCore
import ImageIO
import SwiftUI

/// A picture an item names, drawn where its line is (the description), at the history entry that
/// attached it, and beside the buttons in Needs you. The file is decoded off the main thread, scaled down
/// as it is read, so a large screenshot never holds the window up. A file the cloud has not delivered yet
/// shows as a tile and is asked for; the tile fills when it arrives. A click opens it full size.
struct PictureView: View {
    enum Size {
        case full, thumbnail

        var maxHeight: CGFloat { self == .full ? 480 : 120 }
        var maxWidth: CGFloat { self == .full ? .infinity : 200 }
        /// The longest side the thumbnail is decoded at, in pixels: twice the shown size, for a Retina screen.
        var decodePixels: Int { self == .full ? 2000 : 480 }
    }

    @EnvironmentObject private var model: AppModel
    @StateObject private var loader = PictureLoader()
    let line: Pictures.Line
    var size: Size = .full

    var body: some View {
        let url = model.pictureURL(line)
        VStack(alignment: .leading, spacing: 4) {
            picture(url)
            if size == .full, !line.caption.isEmpty {
                Text(line.caption).font(Theme.caption).foregroundStyle(Color(Theme.muted))
            }
        }
        .onAppear { loader.load(url, decodePixels: size.decodePixels) }
        .onChange(of: url) { _, next in loader.load(next, decodePixels: size.decodePixels) }
    }

    @ViewBuilder private func picture(_ url: URL?) -> some View {
        switch loader.state {
        case .ready(let image):
            Image(decorative: image, scale: 2)
                .resizable()
                .aspectRatio(contentMode: .fit)
                // the corners and the hairline on the picture itself, then the room it may take
                .clipShape(RoundedRectangle(cornerRadius: FlatLook.corner))
                .overlay(RoundedRectangle(cornerRadius: FlatLook.corner).strokeBorder(Color(Theme.line), lineWidth: 1))
                .frame(maxWidth: size.maxWidth, maxHeight: size.maxHeight, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { if let url { PictureWindow.show(url, caption: line.caption) } }
                .help(line.caption.isEmpty ? "Click to see it full size" : "\(line.caption). Click to see it full size")
                .accessibilityLabel(line.caption.isEmpty ? "Picture" : line.caption)
                .accessibilityAddTraits(.isImage)
        case .loading: tile("Loading \(line.file)")
        case .cloud: tile("In the cloud: downloading \(line.file)")
        case .missing: tile("Missing: \(line.path)")
        case .unreadable: tile("Cannot be read: \(line.path)")
        }
    }

    private func tile(_ text: String) -> some View {
        Text(text)
            .font(Theme.caption)
            .foregroundStyle(Color(Theme.muted))
            .lineLimit(2)
            .padding(10)
            .frame(maxWidth: min(size.maxWidth, 320), minHeight: size == .full ? 60 : 40, alignment: .leading)
            .background(Color(Theme.paper), in: RoundedRectangle(cornerRadius: FlatLook.corner))
            .overlay(RoundedRectangle(cornerRadius: FlatLook.corner).strokeBorder(Color(Theme.line), lineWidth: 1))
    }
}

/// Reads one picture for the view: a placeholder is asked for and waited on (up to two minutes), then the
/// file is decoded at the size the view needs. All of it off the main thread.
@MainActor final class PictureLoader: ObservableObject {
    enum State {
        case loading, cloud, missing, unreadable
        case ready(CGImage)
    }

    @Published private(set) var state: State = .loading
    private var task: Task<Void, Never>?

    func load(_ url: URL?, decodePixels: Int) {
        task?.cancel()
        guard let url else { state = .missing; return }
        state = .loading
        task = Task.detached(priority: .utility) { [weak self] in
            guard FileManager.default.fileExists(atPath: url.path) else { await self?.set(.missing); return }
            let availability = SystemFileAvailability()
            if !availability.isLocal(url) {
                await self?.set(.cloud)
                try? availability.requestDownload(url)
                for _ in 0..<120 where !availability.isLocal(url) {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard availability.isLocal(url) else { return }
            }
            if Task.isCancelled { return }
            let image = PictureLoader.decode(url, maxPixels: decodePixels)
            await self?.set(image.map { .ready($0) } ?? .unreadable)
        }
    }

    private func set(_ next: State) { state = next }

    /// The picture at most `maxPixels` on its longest side, read without decoding the whole of a big file.
    nonisolated static func decode(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// A picture full size, in a window of its own: scaled down to fit the screen when it is larger, the
/// caption as the title, Esc or Cmd-W to close. The file is already on this Mac when it opens.
enum PictureWindow {
    private static var open: [NSWindow] = []

    static func show(_ url: URL, caption: String) {
        guard let image = NSImage(contentsOf: url) else { return }
        let pixels = image.representations.first.map { NSSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        var size = NSSize(width: pixels.width / scale, height: pixels.height / scale)
        let fit = min(1, screen.width * 0.9 / max(size.width, 1), screen.height * 0.9 / max(size.height, 1))
        size = NSSize(width: max(240, size.width * fit), height: max(160, size.height * fit))
        let window = ClosingWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                   backing: .buffered, defer: false)
        window.title = caption.isEmpty ? url.lastPathComponent : caption
        window.isReleasedWhenClosed = false
        let view = NSImageView(image: image)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setAccessibilityLabel(window.title)
        window.contentView = view
        window.center()
        open.append(window)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { note in
            open.removeAll { $0 === note.object as AnyObject }
        }
        window.makeKeyAndOrderFront(nil)
    }
}

/// Esc closes it, as a sheet would.
private final class ClosingWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

extension AppModel {
    /// Where a picture's file is on this Mac, or nil when the plan or the item it names is not there.
    func pictureURL(_ line: Pictures.Line) -> URL? {
        guard let dir = storeURL, let path = store.picturePath(line) else { return nil }
        return dir.appendingPathComponent(path)
    }
}
