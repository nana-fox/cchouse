import CCHCore
import SwiftUI

struct DesktopGrantPrompt {
    let id = UUID()
    let runtime: AccountRuntime
    let grant: DesktopAppRegistration.Grant
    let running: Bool

    var confirm: String {
        running ? DesktopAppUX.enableOnStop : DesktopAppUX.allowOpen
    }
}

struct DesktopOpenPrompt {
    let runtime: AccountRuntime
    let name: String
    let selection: DesktopArtifactStore.Selection
    let kind: DesktopAppRowSpec.Open
    let currentVersion: String?
    let allowCurrent: Bool
    var needsRestartForMemory: Bool = false
    var needsSystemUpgrade: Bool = false
    var needsRestartForOther: Bool = false
    var clearsUpgradeSkip: Bool = false
    var sourceVM: UUID? = nil
    var grant: DesktopAppRegistration.Grant? = nil

    var needsRestart: Bool {
        needsRestartForMemory || needsRestartForOther || (needsSystemUpgrade && sourceVM != nil)
    }

    @MainActor var message: String {
        let permission = grant == nil ? DesktopAppUX.permissionNote :
            DesktopAppUX.grantMessage(runtime.config.displayName)
        if kind == .chooseUpdate, let currentVersion {
            return Self.updateMessage(account: runtime.config.displayName, current: currentVersion, target: selection.app.version)
        }
        if needsRestart {
            return DesktopAppUX.restartNote(account: runtime.config.displayName) + "\n\n" + permission
        }
        if needsSystemUpgrade {
            return DesktopAppUX.stoppedUpgradeNote + "\n\n" + permission
        }
        return permission
    }

    static func updateMessage(account: String, current: String, target: String) -> String {
        "仅更新环境「\(account)」中的应用。\n\(current) → \(target)"
    }

    var title: String {
        if grant != nil { return "允许此环境使用并安装「\(name)」？" }
        return kind == .firstInstall ? "安装「\(name)」？" : "更新「\(name)」？"
    }
}

struct DesktopAppAction {
    let id = UUID()
    var work: DesktopAppRowSpec.Work?
    var progressText: String?
    var failure: DesktopAppRowSpec.Failure?
    var awaitingRestart = false
}

/// Checked again by the guest write queue when a focus request is about to leave the host.
final class DesktopFocusRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCurrent: Bool { lock.withLock { !cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

struct DesktopAppWorkspace: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var rt: AccountRuntime

    var body: some View {
        let projection = rt.desktopAppProjection
        let isAppFocused: Bool = {
            if case .app = projection.focus { return true }
            return false
        }()
        let showingGuestDisplay = rt.vmState == .running && projection.installed?.hasWindow == true && isAppFocused
        GuestSurfaceOverlay(rt: rt, showsInteractiveChrome: showingGuestDisplay) {
            if showingGuestDisplay {
                GuestDisplayRepresentable(rt: rt)
            } else if let row = model.desktopRow(for: rt) {
                let showsReason = rt.vmState != .stopped || row.spec.open == .disabled || row.spec.canUpdate
                VStack(spacing: 14) {
                    if rt.vmState == .stopped {
                        Image(systemName: "power.circle")
                            .font(.cc(.hero, weight: .light)).foregroundStyle(Palette.ink3)
                            .accessibilityHidden(true)
                    }
                    Text(rt.vmState == .stopped ? StoppedPage.title : DesktopAppUX.shortName)
                        .font(.cc(.title, weight: .semibold)).foregroundStyle(Palette.ink)
                    if showsReason {
                        if !(rt.vmState == .stopped && row.spec.text == StoppedPage.title) {
                            Text(row.spec.text).font(.cc(.footnote))
                                .foregroundStyle(row.spec.red ? Palette.red : Palette.ink2)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        }
                        if let note = row.spec.note {
                            Text(note).font(.cc(.caption))
                                .foregroundStyle(Palette.ink2)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        }
                    }
                    if row.spec.open == .disabled, let remedy = row.spec.remedy {
                        HStack(spacing: 10) {
                            if let secondary = row.spec.secondaryRemedy {
                                Button(secondary.title) { model.performDesktopRemedy(secondary, for: rt) }
                                    .buttonStyle(.cc)
                            }
                            if rt.vmState == .stopped {
                                Button(remedy.title) { model.performDesktopRemedy(remedy, for: rt) }
                                    .buttonStyle(.ccPrimary)
                            } else {
                                Button(remedy.title) { model.performDesktopRemedy(remedy, for: rt) }
                                    .buttonStyle(.cc)
                            }
                        }
                    } else {
                        HStack(spacing: 10) {
                            DesktopAppOpenButton(name: DesktopAppUX.shortName, spec: row.spec,
                                                 primary: rt.vmState == .stopped,
                                                 stoppedTitle: rt.vmState == .stopped ? "启动并打开" : nil) {
                                model.requestDesktopOpen(rt)
                            }
                            if row.spec.canUpdate {
                                Button("更新…") { model.desktopCoordinator.requestDesktopUpdate(rt) }
                                    .buttonStyle(.ccLink)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DesktopAppOpenButton: View {
    let name: String
    let spec: DesktopAppRowSpec
    var primary: Bool = false
    var stoppedTitle: String? = nil
    var overview = false
    let action: () -> Void

    var body: some View {
        if spec.open == .progress {
            ProgressView().controlSize(.small).accessibilityLabel("正在打开 \(name)")
        } else {
            let title = stoppedTitle ?? (spec.open == .reconnect ? "重新连接" : "打开")
            let button = Button(title, action: action)
                .disabled(spec.open == .disabled)
                .accessibilityLabel("\(title) \(name)")
                .help(spec.open == .disabled ? spec.help ?? spec.text : "")
            if primary {
                button.buttonStyle(.ccPrimary)
            } else if overview {
                button.buttonStyle(.overviewAction)
            } else {
                button.buttonStyle(.cc)
            }
        }
    }
}
