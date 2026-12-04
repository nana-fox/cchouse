import Foundation

// Compile alongside the production CCHCore/BaseManifest.swift.
@main
struct GateManifest {
    static func main() {
        do {
            try parse()
        } catch {
            FileHandle.standardError.write(Data("m1-gate manifest: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func parse() throws {
        let path = URL(fileURLWithPath: CommandLine.arguments[1])
        let release = try BaseManifest.decode(Data(contentsOf: path))
        let metadata: [String: Any] = [
            "disk_id": release.diskID,
            "base_efi_sha256": release.efi.sha256,
            "base_version": release.version,
            "base_disk_sha256": release.disk.sha256,
        ]
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        FileHandle.standardOutput.write(data)
    }
}
