import CCHCore
import Foundation

enum HostPluginActivation {
    static func snapshot(_ activation: PluginHostActivation, in paths: CCHPaths) -> HostActivationSnapshot {
        activation.snapshot { endpoint(for: $0, in: paths) }
    }

    /// Combine the shared disk read with current session facts only when projecting a row.
    @MainActor
    static func row(_ snapshot: HostActivationSnapshot, entry: PluginLibrary.Entry,
                    runtime: AccountRuntime) -> HostActivationSnapshot {
        snapshot.projected(account: runtime.id, pluginID: entry.id, installed: entry.state == .installed,
                           runtime: runtime.plugins.runtimeAvailability(entry))
    }

    /// `reason` is the structured cause for the card and the CLI. No case carries a token.
    struct UseFailure: Error {
        let reason: PluginHostActivation.Failure
        let port: UInt16?
        let plugin: String
        /// Named in the CLI hint so `--force` reaches the same account again.
        let account: AccountID

        /// The CLI text. Only settings that cchouse cannot change get the manual values.
        var message: String {
            switch reason {
            case .loopbackInUse(let url, let stashKeys):
                let base = PluginHostActivation.Key.baseURL.rawValue
                let line = "~/.claude/settings.json 已设置 \(base)=\(url)。如要备份并切换，请运行 cch plugin use \(plugin) -a \(account.rawValue) --force；停止使用时会自动还原。"
                return stashKeys.isEmpty ? line : line + "\n" + Self.stashNotice(stashKeys)
            case .conflict, .unsafeSettings:
                guard let port else { return reason.description }
                return """
                \(reason)

                也可手动配置：
                ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)
                ANTHROPIC_AUTH_TOKEN=<在 cchouse 扩展卡片复制令牌后粘贴>
                """
            default:
                return reason.description
            }
        }

        /// Names only, never values. `limit` shortens the list for the alert; the CLI names every setting.
        static func stashNotice(_ keys: [String], limit: Int? = nil) -> String {
            let shown = limit.map { Array(keys.prefix($0)) } ?? keys
            let more = shown.count < keys.count ? " 等 \(keys.count) 项" : ""
            return "同时暂存，停止使用时还原：" + shown.joined(separator: "、") + more
        }
    }

    static func canUse(_ policy: PluginManifest.HTTP) -> Bool {
        policy.methods.contains("POST") && policy.pathPrefixes.contains(where: "/v1/messages".hasPrefix)
            && policy.responseTypes.contains("text/event-stream") && policy.extraRequestHeaders.contains("anthropic-version")
    }

    static func endpoint(for reference: PluginHostActivation.Reference, in paths: CCHPaths) -> PluginHostActivation.Endpoint? {
        try? checkedEndpoint(for: reference, in: paths)
    }

    /// At launch an unreadable credential does not prove that a connection was revoked.
    static func checkedEndpoint(for reference: PluginHostActivation.Reference, in paths: CCHPaths) throws -> PluginHostActivation.Endpoint? {
        let result = AccountPluginSettings.read(reference.account, in: paths)
        if case .unreadable = result { throw PluginControlError.settingsUnreadable }
        guard case .available(let settings) = result,
              settings.accountInstanceUUID == reference.accountInstanceUUID,
              settings.plugins[reference.pluginID]?.enabled == true,
              let credential = try PluginSecrets(paths: paths).load(reference.account, plugin: reference.pluginID),
              credential.accountInstanceUUID == reference.accountInstanceUUID,
              credential.tokenVersion == reference.tokenVersion else { return nil }
        return .init(port: credential.hostPort, token: credential.token)
    }

    /// Cleanup errors must not prevent listener revocation or credential deletion. The state
    /// remains available for an explicit unuse after the host settings file has been repaired.
    typealias RestoreResult = Result<PluginHostActivation.Restoration?, PluginControlError>

    static func automaticRestore(_ restore: () throws -> PluginHostActivation.Restoration?) -> RestoreResult {
        do {
            let restored = try restore()
            if let result = restored, !result.keptKeys.isEmpty {
                NSLog("cchouse: 宿主扩展设置已被手动修改，未还原：%@", result.keptKeys.joined(separator: "、"))
            }
            return .success(restored)
        } catch {
            NSLog("cchouse: 无法还原宿主扩展设置，请检查 ~/.claude/settings.json 后运行 cch plugin unuse")
            return .failure(.writeFailed)
        }
    }
}
