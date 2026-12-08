@testable import CCHouseKit
import XCTest

final class CLIInstallerTests: XCTestCase {
    func testFreshInstallCreatesBothLinks() throws {
        try withFixture { installer, bundled, paths in
            XCTAssertEqual(installer.status, .notInstalled)
            XCTAssertEqual(try installer.install(), paths[0])
            XCTAssertEqual(installer.status, .installed(paths[0]))
            try assertLinks(paths, to: bundled)
            XCTAssertEqual(try installer.install(), paths[0])
        }
    }

    func testLegacyInstallRepairsInPlaceBeforeUsingEmptyDirectory() throws {
        try withFixture { _, bundled, paths in
            let empty = (paths[0] as NSString).deletingLastPathComponent + "/other/cch"
            let installer = CLIInstaller(bundled: bundled, links: [empty, paths[0]])
            try makeLink(paths[0], to: bundled)
            XCTAssertEqual(installer.status, .stale(paths[0]))
            XCTAssertEqual(try installer.install(), paths[0])
            XCTAssertEqual(installer.status, .installed(paths[0]))
            try assertLinks(paths, to: bundled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: empty))
        }
    }

    func testForeignCompanionBlocksInstall() throws {
        for kind in ForeignEntry.allCases {
            try withFixture { installer, bundled, paths in
                let old = bundled.replacingOccurrences(of: "cchouse.app", with: "cchouse-old.app")
                try makeLink(paths[0], to: old)
                try kind.create(at: paths[1], beside: bundled)
                XCTAssertEqual(installer.status, .foreign(paths[1]))
                XCTAssertThrowsError(try installer.install()) { error in
                    XCTAssertTrue((error as? CLIInstaller.Failure)?.description.contains(paths[1]) == true)
                    if kind == .liveLink || kind == .danglingLink {
                        XCTAssertTrue(String(describing: error).contains("一个指向其他程序的符号链接"))
                    }
                }
                try assertLinks([paths[0]], to: old)
                try kind.assertPreserved(at: paths[1], beside: bundled)
            }
        }
    }

    func testUninstallRemovesCurrentAndStaleLinksAcrossDirectories() throws {
        try withFixture { _, bundled, paths in
            let other = (paths[0] as NSString).deletingLastPathComponent + "/other/cch"
            let installer = CLIInstaller(bundled: bundled, links: [paths[0], other])
            try makeLink(paths[0], to: bundled)
            try makeLink(paths[1], to: bundled.replacingOccurrences(of: "cchouse.app", with: "cchouse-old.app"))
            let foreign = CLIInstaller.claudeLink(for: other)
            try FileManager.default.createDirectory(atPath: (other as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: false)
            try ForeignEntry.danglingLink.create(at: foreign, beside: bundled)
            XCTAssertEqual(installer.uninstall(), [])
            try assertAbsent(paths)
            try ForeignEntry.danglingLink.assertPreserved(at: foreign, beside: bundled)
        }
    }

    func testPrivilegedInstallPublishesFreshAndReplacesLiveAndDanglingLinks() throws {
        try withFixture { _, bundled, paths in
            let command = CLIInstaller.privilegedShellCommand(link: bundled, systemLinks: paths)
            XCTAssertEqual(try run(command), 0)
            try assertLinks(paths, to: bundled)

            let live = bundled.replacingOccurrences(of: "cchouse.app", with: "CCHouse-old.APP")
            try writeFile(live)
            let stale = bundled.replacingOccurrences(of: "cchouse.app", with: "cli/.build/release")
                .replacingOccurrences(of: "/Contents/Resources/bin", with: "")
            try paths.forEach { try FileManager.default.removeItem(atPath: $0) }
            try makeLink(paths[0], to: "../Example's Apps/CCHouse-old.APP/Contents/Resources/bin/cch")
            try makeLink(paths[1], to: stale)
            XCTAssertEqual(try run(command), 0)
            try assertLinks(paths, to: bundled)
        }
    }

    func testPrivilegedInstallRefusesBothNamesBeforeReplacingEither() throws {
        for kind in ForeignEntry.allCases {
            for index in 0...1 {
                try withFixture { _, bundled, paths in
                    let old = bundled.replacingOccurrences(of: "cchouse.app", with: "cchouse-old.app")
                    try makeLink(paths[1 - index], to: old)
                    try kind.create(at: paths[index], beside: bundled)
                    let command = CLIInstaller.privilegedShellCommand(link: bundled, systemLinks: paths)
                    XCTAssertEqual(try run(command), 17, "\(kind) at \(paths[index])")
                    try assertLinks([paths[1 - index]], to: old)
                    try kind.assertPreserved(at: paths[index], beside: bundled)
                }
            }
        }
    }

    func testPrivilegedUninstallRechecksOwnershipAtBothNames() throws {
        for kind in ForeignEntry.allCases {
            for index in 0...1 {
                try withFixture { _, bundled, paths in
                    let currentOrStale = index == 0 ? bundled
                        : bundled.replacingOccurrences(of: "cchouse.app", with: "cchouse-old.app")
                    try makeLink(paths[1 - index], to: currentOrStale)
                    try kind.create(at: paths[index], beside: bundled)
                    let command = CLIInstaller.privilegedShellCommand(link: nil, systemLinks: paths)
                    XCTAssertEqual(try run(command), 0)
                    try assertAbsent([paths[1 - index]])
                    try kind.assertPreserved(at: paths[index], beside: bundled)
                }
            }
        }
    }

    private enum ForeignEntry: CaseIterable {
        case file, directory, liveLink, danglingLink

        private func target(beside bundled: String) -> String {
            (bundled as NSString).deletingLastPathComponent + "/other-command"
        }

        func create(at path: String, beside bundled: String) throws {
            let fm = FileManager.default
            switch self {
            case .file: try Data("keep".utf8).write(to: URL(fileURLWithPath: path))
            case .directory: try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
            case .liveLink, .danglingLink:
                let target = target(beside: bundled)
                if self == .liveLink { try Data("keep".utf8).write(to: URL(fileURLWithPath: target)) }
                try fm.createSymbolicLink(atPath: path, withDestinationPath: target)
            }
        }

        func assertPreserved(at path: String, beside bundled: String) throws {
            switch self {
            case .file:
                XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "keep")
            case .directory:
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path), [])
            case .liveLink, .danglingLink:
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: path), target(beside: bundled))
                XCTAssertEqual(FileManager.default.fileExists(atPath: path), self == .liveLink)
            }
        }
    }

    private func withFixture(_ body: (CLIInstaller, String, [String]) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundled = root.appendingPathComponent("Example's Apps/cchouse.app/Contents/Resources/bin/cch").path
        try writeFile(bundled)
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        let link = bin.appendingPathComponent("cch").path
        try body(CLIInstaller(bundled: bundled, links: [link]), bundled, CLIInstaller.pairedLinks(for: [link]))
    }

    private func writeFile(_ path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    private func makeLink(_ path: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    }

    private func assertLinks(_ paths: [String], to target: String) throws {
        for path in paths {
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: path), target)
        }
    }

    private func assertAbsent(_ paths: [String]) throws {
        for path in paths {
            XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    private func run(_ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
