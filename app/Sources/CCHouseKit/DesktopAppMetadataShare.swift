import CCHCore
import Darwin
import Foundation

/// Per-boot identity media. Keep it separate from the digest store and account data.
final class DesktopAppMetadataShare {
    let url: URL
    private let name: String
    private let parent: PluginDirectory
    private let directory: PluginDirectory
    private let identity: Data

    init(paths: CCHPaths, diskID: String) throws {
        guard PluginRules.validDigest(diskID),
              let root = try PluginDirectory.openRoot(paths.root, prepare: false, verifyOwners: true) else {
            throw DesktopAppError.unavailable
        }
        let parent = try root.ensureDirectory("run", mode: 0o700)
        let name = "desktop-meta-" + UUID().uuidString
        let directory = try parent.createDirectory(name)
        let identity = Data((diskID + "\n").utf8)
        do {
            let file = try directory.createFile("base-disk-id")
            try file.write(contentsOf: identity)
            guard fchmod(file.fileDescriptor, 0o444) == 0, fchmod(directory.fd, 0o555) == 0 else {
                throw DesktopAppError.unavailable
            }
            try file.synchronize()
            url = try directory.kernelURL()
        } catch {
            Self.remove(name: name, directory: directory, parent: parent)
            throw error
        }
        self.parent = parent
        self.name = name
        self.directory = directory
        self.identity = identity
    }

    deinit { Self.remove(name: name, directory: directory, parent: parent) }

    func isStillInPlace() -> Bool {
        guard let byPath = try? PluginDirectory.openRoot(url, prepare: false, verifyOwners: true),
              directory.matches(byPath),
              let mode = try? PluginFiles.stat(directory.fd).st_mode, mode & 0o7777 == 0o555,
              let names = try? directory.names(limit: 1), names == [Data("base-disk-id".utf8)],
              let file = try? directory.openRegular("base-disk-id", mode: 0o444),
              (try? file.read(upToCount: 66)) == identity else { return false }
        return true
    }

    private static func remove(name: String, directory: PluginDirectory, parent: PluginDirectory) {
        guard let current = try? parent.openDirectory(name), directory.matches(current),
              fchmod(directory.fd, 0o700) == 0 else { return }
        _ = unlinkat(directory.fd, "base-disk-id", 0)
        _ = unlinkat(parent.fd, name, AT_REMOVEDIR)
    }
}
