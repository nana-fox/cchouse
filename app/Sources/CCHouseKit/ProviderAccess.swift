import CCHCore
import Foundation

/// Identity of a live read. A sync for another service does not change this identity.
struct ProviderAccess {
    struct Key: Hashable {
        let runtime: ObjectIdentifier
        let vm: UUID
        let connection: Int
        let network: Int
        let route: UUID
        let instance: String
        let supported: Bool
    }

    let key: Key
    let admit: @Sendable () -> Bool

    @MainActor
    func matches(_ rt: AccountRuntime) -> Bool {
        key.runtime == ObjectIdentifier(rt) && rt.readyVM == key.vm && rt.guest.isConnected
            && rt.guest.connectionGeneration == key.connection && rt.netGeneration == key.network
            && rt.phase == .online && rt.lifecycleRefusal == nil && admit()
    }

    @MainActor
    func read(_ action: ProviderQuery, from rt: AccountRuntime,
              current: @MainActor () -> Bool) async throws -> ProviderDirectory {
        guard matches(rt), current() else { throw ProviderReadError.unavailable }
        guard key.supported else { throw ProviderReadError.environmentUnsupported }
        let request = GuestPluginProtocol.Management(pluginID: "magpie", instanceID: key.instance, action: action)
        let directory = try await rt.guest.providers(request, admit: admit)
        try Task.checkCancellation()
        guard matches(rt), current() else { throw ProviderReadError.unavailable }
        let rows = directory.providers.map { provider -> ProviderDirectory.Row in
            let kind: ProviderDirectory.Row.Kind = switch provider.kind {
            case .subscription: .subscription
            case .api: .api
            case .other: .other
            }
            return .init(id: provider.id, name: provider.name, kind: kind, models: provider.modelCount)
        }
        return ProviderDirectory(complete: directory.complete, rows: rows, total: directory.total, models: directory.models)
    }
}
