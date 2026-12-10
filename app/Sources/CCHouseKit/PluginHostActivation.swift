import CCHCore
import Foundation

enum HostPluginActivation {
    struct UseFailure: Error {
        let reason: PluginHostActivation.Failure
        let port: UInt16

        var message: String {
            guard reason == .unsafeSettings else { return reason.description }
            return """
            \(reason)
            ANTHROPIC_BASE_URL=http://127.0.0.1:\(port)
            ANTHROPIC_AUTH_TOKEN=<在 cchouse 扩展卡片复制令牌后粘贴>
            """
        }
    }

    static func canUse(_ policy: PluginManifest.HTTP) -> Bool {
        policy.methods.contains("POST") && policy.pathPrefixes.contains(where: "/v1/messages".hasPrefix)
            && policy.responseTypes.contains("text/event-stream") && policy.extraRequestHeaders.contains("anthropic-version")
    }

    static func endpoint(for reference: PluginHostActivation.Reference, in paths: CCHPaths) -> PluginHostActivation.Endpoint? {
        guard case .available(let settings) = AccountPluginSettings.read(reference.account, in: paths),
              settings.accountInstanceUUID == reference.accountInstanceUUID,
              settings.plugins[reference.pluginID]?.enabled == true,
              let credential = try? PluginSecrets(paths: paths).load(reference.account, plugin: reference.pluginID),
              credential.accountInstanceUUID == reference.accountInstanceUUID,
              credential.tokenVersion == reference.tokenVersion else { return nil }
        return .init(port: credential.hostPort, token: credential.token)
    }

    /// Cleanup errors must not prevent listener revocation or credential deletion. The state
    /// remains available for an explicit unuse after the host settings file has been repaired.
    static func automaticRestore(_ restore: () throws -> PluginHostActivation.Restoration?) -> Error? {
        do {
            if let result = try restore(), !result.keptKeys.isEmpty {
                NSLog("cchouse: 宿主扩展设置已被手动修改，未还原：%@", result.keptKeys.joined(separator: "、"))
            }
            return nil
        } catch {
            NSLog("cchouse: 无法还原宿主扩展设置，请检查 ~/.claude/settings.json 后运行 cch plugin unuse")
            return PluginControlError.writeFailed
        }
    }
}
