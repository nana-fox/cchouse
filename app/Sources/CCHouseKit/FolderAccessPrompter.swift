import AppKit
import CCHCore

/// 允许访问文件夹？ for `cch` attach requests, as its own floating window (never a sheet or SwiftUI
/// alert, which a visible sheet such as the new-account wizard would block indefinitely).
/// One prompt at a time, queued; unanswered prompts are denied after `timeout`.
@MainActor
final class FolderAccessPrompter: NSObject {
    struct Request {
        let snapshot: FolderSnapshot
        let accountName: String
        let reply: (Bool) -> Void
    }

    nonisolated static let defaultTimeout: TimeInterval = 60

    private var queue: [Request] = []
    private var current: (request: Request, alert: NSAlert, timer: Timer)?
    private let timeout: TimeInterval
    /// Called when a prompt expires unanswered (for a toast).
    var onTimeout: ((Request) -> Void)?

    init(timeout: TimeInterval = FolderAccessPrompter.defaultTimeout) { self.timeout = timeout }

    var isShowing: Bool { current != nil }

    func enqueue(_ r: Request) {
        queue.append(r)
        if current == nil { showNext() }
    }

    private func showNext() {
        guard current == nil, !queue.isEmpty else { return }
        let r = queue.removeFirst()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "允许访问文件夹？"
        let name = (r.snapshot.realPath as NSString).lastPathComponent
        alert.informativeText = "允许 \(r.accountName) 读写「\(name)」（\(FolderPolicy.display(r.snapshot.realPath))）？它看不到其他文件。"
            + "\n\n\(Int(timeout)) 秒内未确认将自动拒绝。"
        let allow = alert.addButton(withTitle: "允许")
        let deny = alert.addButton(withTitle: "拒绝")
        deny.keyEquivalent = "\u{1b}"
        allow.target = self; allow.action = #selector(allowTapped)
        deny.target = self; deny.action = #selector(denyTapped)
        alert.layout()
        let w = alert.window
        w.level = .modalPanel
        w.appearance = NSAppearance(named: .aqua)
        w.center()
        let timer = mainTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            guard let self, let cur = self.current else { return }
            self.onTimeout?(cur.request)
            self.finish(false)
        }
        current = (r, alert, timer)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func allowTapped() { finish(true) }
    @objc private func denyTapped() { finish(false) }

    private func finish(_ ok: Bool) {
        guard let cur = current else { return }
        current = nil
        cur.timer.invalidate()
        cur.alert.window.orderOut(nil)
        cur.request.reply(ok)
        showNext()
    }

    /// App quitting: deny everything still pending.
    func denyAll() {
        let pending = queue
        queue.removeAll()
        if current != nil { finish(false) }
        pending.forEach { $0.reply(false) }
    }
}
