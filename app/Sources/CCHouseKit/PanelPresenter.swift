import AppKit

/// Shows open / save panels as a sheet. Every NSOpenPanel / NSSavePanel sheet goes through here.
///
/// A window that already shows a sheet (a SwiftUI `.sheet` such as 偏好设置 or 新建账号 on the main window)
/// queues any further sheet until that one closes: 「导出诊断包…」 from the 帮助 menu then never showed its
/// save panel (issue #3). The panel goes on the frontmost sheet instead, which AppKit stacks on top.
enum PanelPresenter {
    /// The window a panel sheet is attached to: the innermost sheet of `window`, or `window` itself.
    static func host(for window: NSWindow?) -> NSWindow? {
        var host = window
        while let sheet = host?.attachedSheet { host = sheet }
        return host
    }

    static func present(_ panel: NSSavePanel, over window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let host = host(for: window) {
            panel.beginSheetModal(for: host, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    @MainActor
    static func present(_ alert: NSAlert, over window: NSWindow, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let host = host(for: window) ?? window
        alert.beginSheetModal(for: host, completionHandler: completion)
    }

    @MainActor
    static func present(_ alert: NSAlert, over window: NSWindow) async -> NSApplication.ModalResponse {
        let host = host(for: window) ?? window
        guard !Task.isCancelled else { return .cancel }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: host) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            DispatchQueue.main.async {
                if alert.window.sheetParent === host { host.endSheet(alert.window, returnCode: .cancel) }
            }
        }
    }
}
