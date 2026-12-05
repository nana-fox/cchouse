import CCHCore
@testable import CCHouseKit
import Virtualization
import XCTest

final class VMFactoryMediaTests: XCTestCase {
    func testMissingDiskReportsAccountAndFilename() throws {
        try withConfiguration { inputs in
            _ = try VZEFIVariableStore(creatingVariableStoreAt: inputs.paths.efi(inputs.config.id))
            assertMediaError(inputs, "账号 fixture 的系统盘 disk.raw 缺失或不是普通文件，请恢复该文件或删除账号")
        }
    }

    func testMissingEFIReportsAccountAndFilename() throws {
        try withConfiguration { inputs in
            try Data(count: 4096).write(to: inputs.paths.disk(inputs.config.id))
            assertMediaError(inputs, "账号 fixture 的 EFI 文件 efi.nvram 缺失或不是普通文件，请恢复该文件或删除账号")
        }
    }

    func testDirectoryIsRejectedAsDisk() throws {
        try withConfiguration { inputs in
            let id = inputs.config.id
            try FileManager.default.createDirectory(at: inputs.paths.disk(id), withIntermediateDirectories: false)
            _ = try VZEFIVariableStore(creatingVariableStoreAt: inputs.paths.efi(id))
            assertMediaError(inputs, "账号 fixture 的系统盘 disk.raw 缺失或不是普通文件，请恢复该文件或删除账号")
        }
    }

    func testSymlinkToRegularFileIsRejectedAsEFI() throws {
        try withConfiguration { inputs in
            let id = inputs.config.id
            try Data(count: 4096).write(to: inputs.paths.disk(id))
            let efi = inputs.paths.root.appendingPathComponent("other.nvram")
            _ = try VZEFIVariableStore(creatingVariableStoreAt: efi)
            try FileManager.default.createSymbolicLink(at: inputs.paths.efi(id), withDestinationURL: efi)
            assertMediaError(inputs, "账号 fixture 的 EFI 文件 efi.nvram 缺失或不是普通文件，请恢复该文件或删除账号")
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
