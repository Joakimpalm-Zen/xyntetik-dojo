// swift-tools-version:6.0
import Foundation
import PackageDescription

// With the Command Line Tools, a rebuild of the test target sometimes runs without the
// swift-testing macro plugin path ("plugin for module 'TestingMacros' not found").
// Passing the path explicitly makes every test build find it.
// The path belongs to the Command Line Tools only: with an Xcode on the machine (a CI runner, say) the
// active toolchain is Xcode's, whose plugin server cannot load the Command Line Tools' plugin.
let cltTestingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let developerDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? ""
let xcodeInstalled = ((try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [])
    .contains { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }
let usingCLT = developerDir.contains("CommandLineTools") || (developerDir.isEmpty && !xcodeInstalled)
let testSettings: [SwiftSetting] = usingCLT && FileManager.default.fileExists(atPath: cltTestingPlugins)
    ? [.unsafeFlags(["-plugin-path", cltTestingPlugins])]
    : []

// The window is AppKit and SwiftUI, so the app and its tests are built on macOS only. On Linux the
// package is XHSCore and its tests; CryptoKit's SHA-256 comes from swift-crypto there.
var products: [Product] = []
var targets: [Target] = [
    .target(
        name: "XHSCore",
        dependencies: [.product(name: "BockaCore", package: "bocka"),
                       .product(name: "SwiftTerm", package: "SwiftTerm"),
                       .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]
    ),
    .testTarget(
        name: "XHSCoreTests",
        dependencies: ["XHSCore", .product(name: "BockaCore", package: "bocka"),
                       .product(name: "SwiftTerm", package: "SwiftTerm")],
        swiftSettings: testSettings
    ),
]
#if os(macOS)
products.append(.executable(name: "XyntetikDojo", targets: ["XHSApp"]))
targets += [
    .executableTarget(
        name: "XHSApp",
        dependencies: ["XHSCore", .product(name: "SwiftTerm", package: "SwiftTerm"),
                       // The plan's part of the window: Bocka's own views, from its package beside this one.
                       .product(name: "BockaUI", package: "bocka")]
    ),
    // Fixtures: bytes recorded from real harnesses, which the tests read by path (D38)
    .testTarget(name: "XHSAppTests", dependencies: ["XHSApp"], exclude: ["Fixtures"], swiftSettings: testSettings),
]
#else
// The Linux window: GTK 4 and VTE through a small C layer (CDojoUI), with XHSCore under it.
products.append(.executable(name: "xyntetik-dojo", targets: ["XHSLinux"]))
targets += [
    .testTarget(name: "XHSLinuxTests", dependencies: ["XHSLinux"]),
    .systemLibrary(name: "CVte", pkgConfig: "vte-2.91-gtk4",
                   providers: [.apt(["libvte-2.91-gtk4-dev", "libgtk-4-dev"])]),
    .target(name: "CDojoUI", dependencies: ["CVte"]),
    .executableTarget(
        name: "XHSLinux",
        dependencies: ["XHSCore", "CDojoUI", .product(name: "SwiftTerm", package: "SwiftTerm"),
                       // The plan's part of the window: Bocka's own widgets, from its package beside this one.
                       .product(name: "BockaGTK", package: "bocka")]
    ),
]
#endif

let package = Package(
    name: "XyntetikDojo",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(path: "bocka"),
    ],
    targets: targets,
    swiftLanguageModes: [.v5]
)
