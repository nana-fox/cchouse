import CCHCore
import CryptoKit
import Darwin
import Foundation

/// Validate all paths and implicit directories before making any directory entries on disk.
struct PluginArtifactTree {
    private final class Node {
        let name: String
        let path: String
        var members: [String: Node] = [:]
        var file: PluginTar.Member?
        var explicit = false

        init(name: String, path: String) {
            self.name = name
            self.path = path
        }
    }

    private let root = Node(name: "", path: "")
    let manifest: PluginManifest

    init(tar: FileHandle) throws {
        let members = try PluginTar.members(in: tar)
        var count = 0
        for member in members {
            guard let components = PluginRules.pathComponents(member.path) else { throw PluginStoreError.pluginInvalid }
            var directory = root
            for (index, name) in components.enumerated() {
                let key = name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                let node: Node
                if let existing = directory.members[key] {
                    guard name.utf8.elementsEqual(existing.name.utf8) else { throw PluginStoreError.pluginInvalid }
                    node = existing
                } else {
                    guard count < PluginTar.maxEntries else { throw PluginStoreError.pluginInvalid }
                    count += 1
                    let path = directory.path.isEmpty ? name : directory.path + "/" + name
                    node = Node(name: name, path: path)
                    directory.members[key] = node
                }
                guard node.file == nil else { throw PluginStoreError.pluginInvalid }
                if index == components.count - 1 {
                    guard !node.explicit else { throw PluginStoreError.pluginInvalid }
                    if !member.isDirectory {
                        guard node.members.isEmpty else { throw PluginStoreError.pluginInvalid }
                        node.file = member
                    }
                    node.explicit = true
                }
                directory = node
            }
        }

        guard let entry = members.first(where: { $0.path.utf8.elementsEqual("plugin.json".utf8) }),
              !entry.isDirectory, entry.mode == 0o644, entry.size <= PluginManifest.maxBytes
        else { throw PluginStoreError.pluginInvalid }
        try tar.seek(toOffset: entry.offset)
        do {
            manifest = try PluginManifest.decode(PluginFiles.readExactly(tar, count: entry.size))
        } catch { throw PluginStoreError.pluginInvalid }

        let entryPath = manifest.entry
        guard let executable = members.first(where: { $0.path.utf8.elementsEqual(entryPath.utf8) }),
              !executable.isDirectory, executable.mode == 0o755, executable.size >= 64
        else { throw PluginStoreError.pluginInvalid }
        try tar.seek(toOffset: executable.offset)
        let elf = try PluginFiles.readExactly(tar, count: 64)
        guard elf.prefix(7).elementsEqual([0x7f, 69, 76, 70, 2, 1, 1]),   // ELF64, little-endian
              elf[16..<18].elementsEqual([2, 0]) || elf[16..<18].elementsEqual([3, 0]),
              elf[18..<24].elementsEqual([183, 0, 1, 0, 0, 0]),              // AArch64, ELF v1
              elf[52..<54].elementsEqual([64, 0]) else { throw PluginStoreError.pluginInvalid }
    }

    func materialize(from tar: FileHandle, into directory: PluginDirectory) throws -> String {
        var digestNodes: [PluginTreeDigest.Node] = []
        try materialize(root, from: tar, into: directory, sealDirectory: false, digestNodes: &digestNodes)
        return PluginTreeDigest.digest(digestNodes)
    }

    private func materialize(_ node: Node, from tar: FileHandle, into directory: PluginDirectory, sealDirectory: Bool = true,
                             digestNodes: inout [PluginTreeDigest.Node]) throws {
        for child in node.members.values {
            if let member = child.file {
                let target = try directory.createFile(child.name)
                try tar.seek(toOffset: member.offset)
                let digest = try Self.hashFile(tar, bytes: member.size, copyingTo: target)
                let executable = child.path.utf8.elementsEqual(manifest.entry.utf8)
                try PluginFiles.requirePlainMetadata(target.fileDescriptor)
                guard fchmod(target.fileDescriptor, executable ? 0o555 : 0o444) == 0
                else { throw PluginStoreError.storeUnavailable }
                try target.synchronize()
                digestNodes.append(.init(child.path, contents: .file(length: member.size, sha256: digest, executable: executable)))
            } else {
                let target = try directory.createDirectory(child.name)
                try materialize(child, from: tar, into: target, digestNodes: &digestNodes)
                digestNodes.append(.init(child.path, contents: .directory))
            }
        }
        try verifyNames(node, in: directory)
        try PluginFiles.requirePlainMetadata(directory.fd)
        guard (!sealDirectory || fchmod(directory.fd, 0o555) == 0), fsync(directory.fd) == 0
        else { throw PluginStoreError.storeUnavailable }
    }

    /// An existing artifact is reusable only when its on-disk tree matches the verified candidate.
    func verifyPublished(_ directory: PluginDirectory, expectedDigest: String, rootMode: mode_t = 0o555) throws {
        var digestNodes: [PluginTreeDigest.Node] = []
        try readPublished(root, in: directory, mode: rootMode, digestNodes: &digestNodes)
        guard PluginTreeDigest.digest(digestNodes) == expectedDigest else { throw PluginStoreError.pluginInvalid }
    }

    private func readPublished(_ node: Node, in directory: PluginDirectory, mode: mode_t = 0o555,
                               digestNodes: inout [PluginTreeDigest.Node]) throws {
        let info = try PluginFiles.stat(directory.fd)
        guard info.st_uid == geteuid(), info.st_mode & 0o7777 == mode else {
            throw PluginStoreError.pluginInvalid
        }
        try PluginFiles.requirePlainMetadata(directory.fd)
        try verifyNames(node, in: directory)
        for child in node.members.values {
            if let member = child.file {
                let executable = child.path.utf8.elementsEqual(manifest.entry.utf8)
                guard let target = try directory.openRegular(child.name, mode: executable ? 0o555 : 0o444),
                      try PluginFiles.stat(target.fileDescriptor).st_size == member.size
                else { throw PluginStoreError.pluginInvalid }
                try PluginFiles.requirePlainMetadata(target.fileDescriptor)
                let digest = try Self.hashFile(target, bytes: member.size)
                digestNodes.append(.init(child.path, contents: .file(length: member.size, sha256: digest, executable: executable)))
            } else {
                guard let target = try directory.openDirectory(child.name, mode: 0o555)
                else { throw PluginStoreError.pluginInvalid }
                try readPublished(child, in: target, digestNodes: &digestNodes)
                digestNodes.append(.init(child.path, contents: .directory))
            }
        }
    }

    private func verifyNames(_ node: Node, in directory: PluginDirectory) throws {
        let names = try directory.names(limit: node.members.count)
        guard Set(names) == Set(node.members.values.map({ Data($0.name.utf8) }))
        else { throw PluginStoreError.pluginInvalid }
    }

    static func hashFile(_ input: FileHandle, bytes: Int, copyingTo output: FileHandle? = nil) throws -> String {
        var remaining = bytes
        var digest = SHA256()
        while remaining > 0 {
            let piece = try PluginFiles.readExactly(input, count: min(remaining, PluginTar.chunkSize))
            remaining -= piece.count
            digest.update(data: piece)
            try output?.write(contentsOf: piece)
        }
        return PluginTreeDigest.hex(digest.finalize())
    }

    /// Used only for staging owned by this transaction.
    static func discardStaging(_ name: String, in parent: PluginDirectory) throws {
        guard let directory = try parent.openDirectory(name) else { return }
        let info = try PluginFiles.stat(directory.fd)
        guard info.st_uid == geteuid(), [0o700, 0o555].contains(info.st_mode & 0o7777),
              fchmod(directory.fd, 0o700) == 0 else { throw PluginStoreError.storeUnavailable }
        for bytes in try directory.names(limit: PluginTar.maxEntries) {
            guard let child = String(data: bytes, encoding: .utf8) else { throw PluginStoreError.storeUnavailable }
            if unlinkat(directory.fd, child, 0) != 0 {
                try discardStaging(child, in: directory)
            }
        }
        guard unlinkat(parent.fd, name, AT_REMOVEDIR) == 0 else { throw PluginStoreError.storeUnavailable }
    }
}
