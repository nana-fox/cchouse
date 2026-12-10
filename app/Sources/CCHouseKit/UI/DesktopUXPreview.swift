#if DEBUG
import CCHCore
import Foundation

/// Render-only inputs for the existing isolated dev app audit and L3 shots.
struct DesktopUXPreview {
    let account: AccountID
    let installed: Bool
    let window: Bool

    var presentation: AccountDesktopApps.Presentation {
        .init(installed: installed ? .init(version: "1.0.0", digest: String(repeating: "a", count: 64)) : nil)
    }

    var row: DesktopAppRowSpec {
        .derive(.init(installed: installed, knownActive: installed, hasWindow: window, canExit: installed, update: installed))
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

    @MainActor static func sheet(applicationFailure: Bool) -> (services: ExtensionsSheetSpec, applications: ExtensionsSheetSpec) {
        let service = ExtensionsSheetSpec.IndexItem(id: "hello-http", name: "Hello HTTP", version: "0.1.0",
                                                    description: "HTTP 示例服务", installable: true)
        let app = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: DesktopAppUX.name, version: "1.0.0",
                                                description: nil, installable: true)
        let installed = ExtensionsSheetSpec.InstalledItem(id: app.id, name: app.name, version: app.version,
                                                          description: nil, local: false, removing: false)
        return (.derive(listing: .loaded([service]), library: []),
                DesktopExtensionsCatalog.spec(listing: applicationFailure ? .failed("无法连接") : .loaded([app]),
                                              library: applicationFailure ? [installed] : [],
                                              progress: applicationFailure ? nil : .init(receivedBytes: 47_200_000, totalBytes: 121_000_000)))
    }
}
#endif
