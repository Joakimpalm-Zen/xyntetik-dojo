// Reads Needs you through the accessibility API, as VoiceOver does, and presses an answer row.
// The app runs headless (`--shot`, off every screen) on a scratch plan holding one owner decision.
// Needs the terminal to have the Accessibility permission. Writes to the scratch plan only.
//
//   swift tools/ax-answer-rows.swift <BockaApp binary> <scratch plan> <answer to press>
import ApplicationServices
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else { print("usage: ax-answer-rows.swift <BockaApp> <scratch plan> <answer to press>"); exit(2) }
guard AXIsProcessTrusted() else { print("this terminal lacks the Accessibility permission"); exit(2) }
let shot = FileManager.default.temporaryDirectory.appendingPathComponent("ax-\(UUID().uuidString).png").path
let app = Process()
app.executableURL = URL(fileURLWithPath: args[1])
app.arguments = ["--store", args[2], "--needs-you", "--shot", shot]
try app.run()

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func buttons(_ e: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
    guard depth < 60 else { return [] }
    var out: [AXUIElement] = []
    if attr(e, kAXRoleAttribute) as? String == kAXButtonRole { out.append(e) }
    for child in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] { out += buttons(child, depth + 1) }
    return out
}
let root = AXUIElementCreateApplication(app.processIdentifier)
var rows: [AXUIElement] = []
let deadline = Date().addingTimeInterval(1.3)
while Date() < deadline {
    rows = buttons(root).filter { (attr($0, kAXDescriptionAttribute) as? String).map { !$0.isEmpty } ?? false }
    if rows.count >= 3 { break }
    usleep(100_000)
}
var failed = false
for row in rows {
    let label = attr(row, kAXDescriptionAttribute) as? String ?? ""
    let value = attr(row, kAXValueAttribute) as? String ?? ""
    let help = attr(row, kAXHelpAttribute) as? String ?? ""
    var focusable: DarwinBoolean = false
    AXUIElementIsAttributeSettable(row, kAXFocusedAttribute as CFString, &focusable)
    var actions: CFArray?
    AXUIElementCopyActionNames(row, &actions)
    print("button: \(label) | value: \(value.isEmpty ? "-" : value) | help: \(help.isEmpty ? "-" : help) | focusable: \(focusable.boolValue) | actions: \((actions as? [String] ?? []).joined(separator: ","))")
}
if let target = rows.first(where: { attr($0, kAXDescriptionAttribute) as? String == args[3] }) {
    print("press \(args[3]): \(AXUIElementPerformAction(target, kAXPressAction as CFString) == .success ? "ok" : "failed")")
} else {
    print("no button named \(args[3])"); failed = true
}
app.waitUntilExit()
try? FileManager.default.removeItem(atPath: shot)
exit(failed ? 1 : 0)
