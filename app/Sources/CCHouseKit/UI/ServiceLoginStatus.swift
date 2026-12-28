import AppKit
import CCHCore
import SwiftUI

/// Environment CLI identity is independent of the service and its Mac connection.
struct ServiceLoginStatus: View {
    @ObservedObject var rt: AccountRuntime
    let ready: Bool
    var window: @MainActor () -> NSWindow? = { nil }
    // Longer than the guest's eight-second deadline, shorter than the global 90 s fallback.
    var interval: Duration = .seconds(10)

    struct Session: Equatable {
        let runtime: ObjectIdentifier
        let vm: UUID
        let connection: Int
        let network: Int
    }

    var session: Session? {
        guard let vm = rt.readyVM, rt.phase == .online, rt.mode != .offline, rt.guest.isConnected,
              rt.lifecycleRefusal == nil else { return nil }
        let network = rt.netGeneration
        guard rt.bootedMode != .fixedNode || rt.netGate.forwardingIsCurrent(network) else { return nil }
        return Session(runtime: ObjectIdentifier(rt), vm: vm, connection: rt.guest.connectionGeneration, network: network)
    }

    struct Visit {
        let session: Session
        let since = Date()

        func login(_ status: ClaudeStatus?, in current: Session?) -> Bool? {
            guard current == session, let status, status.fetchedAt >= since else { return nil }
            return status.login
        }
    }

    @State private var visit: Visit?

    static func label(_ login: Bool?) -> String {
        switch login {
        case true?: "环境中的 Claude Code 已登录"
        case false?: "环境中的 Claude Code 未登录"
        case nil: "暂时无法确认环境中的 Claude Code 登录状态"
        }
    }

    static func line(_ login: Bool?) -> some View {
        Text(label(login))
            .font(.cc(.body))
            .foregroundStyle(Palette.ink2)
            .accessibilityIdentifier("service.claudeLogin")
    }

    var body: some View {
        let current = session
        Self.line(visit?.login(rt.claude, in: current))
            .task(id: current) {
                guard !Task.isCancelled, current == session else { return }
                visit = current.map { Visit(session: $0) }
                guard let current else { return }
                rt.refreshClaudeStatus()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    guard !Task.isCancelled, current == session else { return }
                    if let window = window(), !window.occlusionState.contains(.visible) { continue }
                    rt.refreshClaudeStatus()
                }
            }
            .onChange(of: ready) { _, running in
                if running, session != nil { rt.refreshClaudeStatus() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if session != nil { rt.refreshClaudeStatus() }
            }
    }
}
