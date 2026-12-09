// Click the same explicit consent controls as a first-time user in the specified test process.
import ApplicationServices
import Foundation

func attribute(_ element: AXUIElement, _ name: CFString) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name, &value) == .success ? value : nil
}

func control(_ identifier: String, in root: AXUIElement) -> AXUIElement? {
    var pending = [root]
    var seen = Set<AXUIElement>()
    while let item = pending.popLast() {
        guard seen.insert(item).inserted else { continue }
        if attribute(item, kAXIdentifierAttribute as CFString) as? String == identifier,
           attribute(item, kAXRoleAttribute as CFString) as? String == kAXButtonRole {
            return item
        }
        pending += attribute(item, kAXChildrenAttribute as CFString) as? [AXUIElement] ?? []
    }
    return nil
}

guard CommandLine.arguments.count == 2, let pid = Int32(CommandLine.arguments[1]), pid > 1,
      AXIsProcessTrusted() else {
    fputs("Runtime acceptance requires a target PID and macOS Accessibility access.\n", stderr)
    exit(1)
}
let app = AXUIElementCreateApplication(pid)
for id in ["first-use.restore", "first-use.confirm"] {
    let deadline = Date().addingTimeInterval(30)
    var pressed = false
    repeat {
        if let button = control(id, in: app), AXUIElementPerformAction(button, kAXPressAction as CFString) == .success {
            pressed = true
        } else { Thread.sleep(forTimeInterval: 0.2) }
    } while !pressed && Date() < deadline
    if !pressed { fputs("Could not activate \(id) in the test app.\n", stderr); exit(1) }
}
