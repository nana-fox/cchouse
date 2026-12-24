import CCHCore
@testable import CCHouseKit
import Virtualization
import XCTest

final class VMFactoryMediaTests: XCTestCase {
    func testDesktopSharesAreReadOnlyAndMaintenanceHasNoNIC() throws {
        try withConfiguration { initial in
            var input = initial
            let id = input.config.id
            try Data(count: 4096).write(to: input.paths.disk(id))
            _ = try VZEFIVariableStore(creatingVariableStoreAt: input.paths.efi(id))
            input.authorizedDesktopDisk = try DesktopDiskIdentity(disk: input.paths.disk(input.config.id))
            XCTAssertNil(try VMFactory.buildConfiguration(input).desktopShareRoot)
            let diskID = String(repeating: "a", count: 64)
            input.config.baseDiskID = diskID
            let other = input.paths.accountDir(id).appendingPathComponent("other.raw")
            try Data(count: 4096).write(to: other)
            var stale = input
            stale.authorizedDesktopDisk = try DesktopDiskIdentity(disk: other)
            XCTAssertNil(try VMFactory.buildConfiguration(stale).desktopShareRoot)
            let direct = try VMFactory.buildConfiguration(input)
            let devices = direct.config.directorySharingDevices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
            let artifact = try XCTUnwrap(devices.first { $0.tag == VMFactory.desktopTag }?.share as? VZSingleDirectoryShare)
            let metadata = try XCTUnwrap(devices.first { $0.tag == VMFactory.desktopMetadataTag }?.share as? VZSingleDirectoryShare)
            XCTAssertTrue(artifact.directory.isReadOnly)
            XCTAssertEqual(artifact.directory.url.resolvingSymlinksInPath(), input.paths.appSHA256Dir.resolvingSymlinksInPath())
            XCTAssertTrue(metadata.directory.isReadOnly)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: metadata.directory.url.path), ["base-disk-id"])
            let identity = metadata.directory.url.appendingPathComponent("base-disk-id")
            XCTAssertEqual(try Data(contentsOf: identity), Data((diskID + "\n").utf8))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: identity.path)[.posixPermissions] as? Int, 0o444)

            var pair: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair), 0)
            defer { pair.forEach { close($0) } }
            input.config.network = .fixedNode
            input.config.proxy = .pendingBinding(for: id)
            input.network = .fixedNode
            input.gatewayFD = pair[0]
            XCTAssertNil(try VMFactory.buildConfiguration(input).desktopShareRoot)
            input.config.proxy?.mode = "single"
            XCTAssertNotNil(try VMFactory.buildConfiguration(input).desktopShareRoot)
            input.network = .offline
            let offline = try VMFactory.buildConfiguration(input)
            XCTAssertEqual(offline.config.networkDevices.count, 1)
            XCTAssertNil(offline.desktopShareRoot)
            input.desktopMaintenance = true
            input.gatewayFD = nil
            let maintenance = try VMFactory.buildConfiguration(input)
            XCTAssertTrue(maintenance.config.networkDevices.isEmpty)
            XCTAssertTrue(maintenance.config.directorySharingDevices.isEmpty)
            try VMFactory.assertIsolation(maintenance.config, mode: .offline, desktopMaintenance: true)
            XCTAssertThrowsError(try VMFactory.assertIsolation(maintenance.config, mode: .offline))
        }
    }

    func testDesktopShareRejectsLinkedRootWithoutBlockingVM() throws {
        try withConfiguration { initial in
            var input = initial
            try Data(count: 4096).write(to: input.paths.disk(input.config.id))
            _ = try VZEFIVariableStore(creatingVariableStoreAt: input.paths.efi(input.config.id))
            input.config.baseDiskID = String(repeating: "a", count: 64)
            input.authorizedDesktopDisk = try DesktopDiskIdentity(disk: input.paths.disk(input.config.id))
            try FileManager.default.createSymbolicLink(at: input.paths.appsDir, withDestinationURL: input.paths.accountsDir)
            let built = try VMFactory.buildConfiguration(input)
            XCTAssertNil(built.desktopShareRoot)
            XCTAssertNil(built.desktopMetadata)
            XCTAssertEqual(built.config.networkDevices.count, 1)
        }
    }

    func testMissingDiskReportsAccountAndFilename() throws {
        try withConfiguration { inputs in
            _ = try VZEFIVariableStore(creatingVariableStoreAt: inputs.paths.efi(inputs.config.id))
            assertMediaError(inputs, "环境 fixture 的系统盘 disk.raw 缺失或不是普通文件，请恢复该文件或删除环境")
        }
    }

    func testMissingEFIReportsAccountAndFilename() throws {
        try withConfiguration { inputs in
            try Data(count: 4096).write(to: inputs.paths.disk(inputs.config.id))
            assertMediaError(inputs, "环境 fixture 的 EFI 文件 efi.nvram 缺失或不是普通文件，请恢复该文件或删除环境")
        }
    }

    func testDirectoryIsRejectedAsDisk() throws {
        try withConfiguration { inputs in
            let id = inputs.config.id
            try FileManager.default.createDirectory(at: inputs.paths.disk(id), withIntermediateDirectories: false)
            _ = try VZEFIVariableStore(creatingVariableStoreAt: inputs.paths.efi(id))
            assertMediaError(inputs, "环境 fixture 的系统盘 disk.raw 缺失或不是普通文件，请恢复该文件或删除环境")
        }
    }

    func testSymlinkToRegularFileIsRejectedAsEFI() throws {
        try withConfiguration { inputs in
            let id = inputs.config.id
            try Data(count: 4096).write(to: inputs.paths.disk(id))
            let efi = inputs.paths.root.appendingPathComponent("other.nvram")
            _ = try VZEFIVariableStore(creatingVariableStoreAt: efi)
            try FileManager.default.createSymbolicLink(at: inputs.paths.efi(id), withDestinationURL: efi)
            assertMediaError(inputs, "环境 fixture 的 EFI 文件 efi.nvram 缺失或不是普通文件，请恢复该文件或删除环境")
        }
    }

    private func assertMediaError(_ inputs: VMFactory.Inputs, _ message: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try VMFactory.buildConfiguration(inputs), file: file, line: line) { error in
            XCTAssertEqual(String(describing: error), message, file: file, line: line)
            XCTAssertEqual(error.localizedDescription, message, file: file, line: line)
        }
    }

    private func withConfiguration(_ test: (VMFactory.Inputs) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-vm-media-\(UUID().uuidString)")
        let paths = CCHPaths(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try DataLayout.prepare(root)
        let id = AccountID("fixture")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        let config = AccountConfig(id: id, displayName: "Fixture", macAddress: "02:00:00:00:00:01",
                                   cpus: 2, memoryMiB: 2048, network: .hostDirect, proxy: nil, machineIdB64: "")
        try test(.init(config: config, paths: paths, network: .hostDirect, gatewayFD: nil,
                       displayPixels: CGSize(width: 1280, height: 800), consoleLog: root.appendingPathComponent("console.log")))
    }
}
