// swift-tools-version:6.0
import Foundation
import PackageDescription

// With the Command Line Tools, a rebuild of the test target sometimes runs without the
// swift-testing macro plugin path ("plugin for module 'TestingMacros' not found").
// Passing the path explicitly makes every test build find it. The path belongs to the
// Command Line Tools only: with Xcode on the machine the active toolchain is Xcode's.
let cltTestingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let developerDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? ""
let xcodeInstalled = ((try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [])
    .contains { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }
let usingCLT = developerDir.contains("CommandLineTools") || (developerDir.isEmpty && !xcodeInstalled)
let testSettings: [SwiftSetting] = usingCLT && FileManager.default.fileExists(atPath: cltTestingPlugins)
    ? [.unsafeFlags(["-plugin-path", cltTestingPlugins])]
    : []

// The CLI target is BockaCLI with the product name bocka, and the app stays BockaApp: a product
// named Bocka next to one named bocka would be the same path on a case-insensitive disk.
var products: [Product] = [
    .executable(name: "bocka", targets: ["BockaCLI"]),
    .library(name: "BockaCore", targets: ["BockaCore"]),
]
var coreDependencies: [Target.Dependency] = [
    .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
]
#if os(Linux)
coreDependencies.append("CBockaLinux")
#endif

var targets: [Target] = [
    .target(name: "BockaCore", dependencies: coreDependencies),
    .executableTarget(name: "BockaCLI", dependencies: ["BockaCore"]),
    .testTarget(name: "BockaCoreTests", dependencies: ["BockaCore"], swiftSettings: testSettings),
]
#if os(macOS)
// The window is a library, BockaUI, and the app a few lines around it: another app can then show
// the plan in a part of its own window.
products += [
    .executable(name: "BockaApp", targets: ["BockaApp"]),
    .library(name: "BockaUI", targets: ["BockaUI"]),
]
targets += [
    .target(name: "BockaUI", dependencies: ["BockaCore"]),
    .executableTarget(name: "BockaApp", dependencies: ["BockaUI"]),
]
#endif
#if os(Linux)
// The window is a library, BockaGTK, and the program a few lines around it: another app can then
// show the plan in a part of its own window.
products += [
    .executable(name: "xyntetik-bocka", targets: ["BockaLinux"]),
    .library(name: "BockaGTK", targets: ["BockaGTK"]),
]
targets += [
    .target(name: "CBockaLinux"),
    .systemLibrary(name: "CGtk4", pkgConfig: "gtk4", providers: [.apt(["libgtk-4-dev"])]),
    .target(name: "CBockaGTK", dependencies: ["CGtk4"]),
    .target(name: "BockaGTK", dependencies: ["BockaCore", "CBockaGTK"]),
    .executableTarget(name: "BockaLinux", dependencies: ["BockaGTK"]),
    // A stand-in for an app that shows the plan as a part of its own window: only for the check that
    // sends real clicks and keys to that form (Tests/gtk/window_click_check.py). Never installed.
    .executableTarget(name: "bocka-part-host", dependencies: ["BockaGTK", "CBockaGTK"], path: "Tests/gtk/PartHost"),
]
#endif

let package = Package(
    name: "XyntetikBocka",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
    ],
    targets: targets,
    swiftLanguageModes: [.v5]
)
