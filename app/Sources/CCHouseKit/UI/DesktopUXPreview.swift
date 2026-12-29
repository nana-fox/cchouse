#if DEBUG
import CCHCore
import Foundation

/// Render-only inputs for the existing isolated dev app audit and L3 shots.
struct DesktopUXPreview {
    let account: AccountID
    let installed: Bool
    let window: Bool
    var active = true

    var presentation: AccountDesktopApps.Presentation {
        .init(installed: installed ? .init(version: "1.0.0", digest: String(repeating: "a", count: 64)) : nil)
    }

    var row: DesktopAppRowSpec {
        .derive(.init(installed: installed, knownActive: installed && active, hasWindow: window,
                      canExit: installed && active, update: installed))
    }

    static func service() throws -> PluginLibrary.Entry {
        let manifest = try PluginManifest.decode(Data(#"""
        {"schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64",
         "entry":"bin/hello-http","health":{"path":"/healthz"},"capabilities":["http"],
         "http":{"methods":["GET"],"path_prefixes":["/v1/"],"response_types":["text/plain"]}}
        """#.utf8))
        let digest = String(repeating: "a", count: 64)
        return .init(manifest: manifest, sha256: digest, treeSHA256: digest, source: .official, now: Date(timeIntervalSince1970: 0))
    }

    @MainActor static func sheet(applicationFailure: Bool, accountName: String? = nil) -> (services: ExtensionsSheetSpec, applications: ExtensionsSheetSpec) {
        let service = ExtensionsSheetSpec.IndexItem(id: "hello-http", name: "Hello HTTP", version: "0.1.0",
                                                    description: "HTTP 示例服务")
        let app = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: DesktopAppUX.name, version: "1.0.0",
                                                description: nil)
        let installed = ExtensionsSheetSpec.InstalledItem(id: app.id, name: app.name, version: app.version,
                                                          description: nil, local: false)
        // Mirror the installed account fixture behind the sheet, including its sidebar entry.
        let hasService = accountName != nil && !applicationFailure
        let account = accountName.map {
            ExtensionsSheetSpec.AccountContext(name: $0, access: .allowed,
                                                installedPluginIDs: hasService ? [service.id] : [])
        }
        let cachedService = ExtensionsSheetSpec.InstalledItem(id: service.id, name: service.name,
            version: service.version, description: service.description, local: false)
        return (.derive(listing: .loaded([service]), library: hasService ? [cachedService] : [], account: account),
                DesktopExtensionsCatalog.spec(listing: applicationFailure ? .failed("无法连接") : .loaded([app]),
                                              library: applicationFailure ? [installed] : [],
                                              progress: applicationFailure ? nil : .init(receivedBytes: 47_200_000, totalBytes: 121_000_000)))
    }
}
#endif
