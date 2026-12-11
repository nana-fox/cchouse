import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

final class GuestBinStoreTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> (CCHPaths, URL) {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let resources = root.appendingPathComponent("guest", isDirectory: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (CCHPaths(root: root.appendingPathComponent("data", isDirectory: true)), resources)
    }

    private func install(_ files: [String: Data], paths: CCHPaths, resources: URL) throws -> GuestBinStore {
        for (name, data) in files { try data.write(to: resources.appendingPathComponent(name)) }
        let sums = files.mapValues { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        return GuestBinStore(paths: paths, resources: resources, checksums: sums)
    }

    func testExtractsVerifiesAndRetainsVersions() async throws {
        let (paths, resources) = try fixture()
        let files = ["cch-guestd": Data("guest daemon".utf8), "cch-open-url": Data("url".utf8),
                     "cch-ime-bridge": Data("future guest binary".utf8)]
        let store = try install(files, paths: paths, resources: resources)
        let provider: GuestBinProviding = store
        async let first = provider.prepareGuestBin()
        async let second = provider.prepareGuestBin()
        let (dir, other) = try await (first, second)
        XCTAssertEqual(dir, other)
        XCTAssertEqual(dir.deletingLastPathComponent(), paths.guestBinDir)
        XCTAssertEqual(dir.lastPathComponent.count, 64)
        XCTAssertEqual(try fm.attributesOfItem(atPath: paths.guestBinDir.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o755)
        for (name, data) in files {
            let binary = dir.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: binary), data)
            XCTAssertEqual(try fm.attributesOfItem(atPath: binary.path)[.posixPermissions] as? Int, 0o755)
        }
        XCTAssertEqual(try store.prepareGuestBin(), dir)
        let next = try install(["cch-guestd": Data("next guest daemon".utf8)], paths: paths, resources: resources)
        XCTAssertNotEqual(try next.prepareGuestBin(), dir)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("cch-guestd")), files["cch-guestd"])
    }

    func testRejectsTamperedCacheAndSymlinks() throws {
        let (paths, resources) = try fixture()
        let payload = Data("guest daemon".utf8)
        let store = try install(["cch-guestd": payload], paths: paths, resources: resources)
        let dir = try store.prepareGuestBin()
        let binary = dir.appendingPathComponent("cch-guestd")
        let source = resources.appendingPathComponent("cch-guestd")
        try Data("tampered".utf8).write(to: binary)
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .checksumMismatch("cch-guestd"))
        }
        try fm.removeItem(at: binary)
        try fm.createSymbolicLink(at: binary, withDestinationURL: source)
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .invalidFile("cch-guestd"))
        }
        try fm.removeItem(at: dir)
        try fm.createSymbolicLink(at: dir, withDestinationURL: resources)
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .invalidDirectory)
        }
    }

    func testRejectsBadSourceBeforeWritingAndValidatesNames() throws {
        let (paths, resources) = try fixture()
        let store = try install(["cch-guestd": Data("original".utf8)], paths: paths, resources: resources)
        let source = resources.appendingPathComponent("cch-guestd")
        try Data("different".utf8).write(to: source)
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .checksumMismatch("cch-guestd"))
        }
        let genuine = resources.appendingPathComponent("other")
        try fm.moveItem(at: source, to: genuine)
        try Data("original".utf8).write(to: genuine)
        try fm.createSymbolicLink(at: source, withDestinationURL: genuine)
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .invalidFile("cch-guestd"))
        }
        let invalid = GuestBinStore(paths: paths, resources: resources, checksums: ["../escape": String(repeating: "0", count: 64)])
        XCTAssertThrowsError(try invalid.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .invalidManifest)
        }
        XCTAssertFalse(fm.fileExists(atPath: paths.guestBinDir.path))
    }

    func testBundleManifestAndDevelopmentFallback() throws {
        let (paths, fixtureResources) = try fixture()
        func bundle(_ name: String, data: Data?) throws -> Bundle {
            let root = fixtureResources.appendingPathComponent("\(name).bundle", isDirectory: true)
            let contents = root.appendingPathComponent("Contents", isDirectory: true)
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleIdentifier": "com.cchouse.fixture.\(name)", "CFBundlePackageType": "BNDL"]
            if let data {
                let guest = resources.appendingPathComponent("guest", isDirectory: true)
                try fm.createDirectory(at: guest, withIntermediateDirectories: true)
                let store = try install(["cch-guestd": data], paths: paths, resources: guest)
                info["CCHGuestBinChecksums"] = store.checksums
            }
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
            return try XCTUnwrap(Bundle(url: root))
        }

        let development = try bundle("development", data: nil)
        XCTAssertNil(try GuestBinStore.bundled(in: paths, bundle: development))
        let data = Data("guest daemon".utf8)
        let packaged = try bundle("packaged", data: data)
        let store = try XCTUnwrap(GuestBinStore.bundled(in: paths, bundle: packaged))
        let dir = try store.prepareGuestBin()
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("cch-guestd")), data)
    }

    func testUpgradesLegacyPrivateVersionDirectoryAndRejectsWritableDirectory() throws {
        let (paths, resources) = try fixture()
        let payload = Data("guest daemon".utf8)
        let store = try install(["cch-guestd": payload], paths: paths, resources: resources)
        let dir = try store.prepareGuestBin()
        XCTAssertEqual(try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        _ = try store.prepareGuestBin()
        XCTAssertEqual(try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(chmod(dir.path, 0o775), 0)
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .invalidDirectory)
        }
    }

    func testCorruptedLegacyPrivateDirectoryStaysPrivate() throws {
        let (paths, resources) = try fixture()
        let store = try install(["cch-guestd": Data("guest daemon".utf8)], paths: paths, resources: resources)
        let dir = try store.prepareGuestBin()
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        try Data("tampered".utf8).write(to: dir.appendingPathComponent("cch-guestd"))
        XCTAssertThrowsError(try store.prepareGuestBin()) {
            XCTAssertEqual($0 as? GuestBinStore.Failure, .checksumMismatch("cch-guestd"))
        }
        XCTAssertEqual(try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int, 0o700)
    }

    @MainActor func testReadOnlyGuestShareInEveryNetworkMode() async throws {
        let (paths, resources) = try fixture()
        try DataLayout.prepare(paths.root)
        let id = AccountID("test-vm")!
        try fm.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: paths.disk(id))
        _ = try VZEFIVariableStore(creatingVariableStoreAt: paths.efi(id))
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &sockets) == 0 else { return XCTFail("socketpair failed") }
        defer { for socket in sockets { close(socket) } }

        for mode in NetworkMode.allCases {
            let config = account(id, mode: mode)
            for dir in [nil, resources] {
                let built = try VMFactory.buildConfiguration(.init(config: config, paths: paths, network: mode,
                    gatewayFD: mode == .hostDirect ? nil : sockets[1], displayPixels: CGSize(width: 1280, height: 800),
                    consoleLog: paths.root.appendingPathComponent("console.log"), guestBinDir: dir))
                try VMFactory.assertIsolation(built.config, mode: mode)
                let devices = built.config.directorySharingDevices.compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }
                let guest = devices.filter { $0.tag == "cchbin" }
                XCTAssertEqual(guest.count, dir == nil ? 0 : 1)
                if let dir {
                    let share = try XCTUnwrap(guest.first?.share as? VZSingleDirectoryShare)
                    XCTAssertTrue(share.directory.isReadOnly)
                    XCTAssertEqual(share.directory.url, dir)
                }
                XCTAssertFalse(devices.contains { $0.tag == VMFactory.darkMarkerTag }, "light is the guest's default")
                // Mutating just the NIC still trips the same guard with the share attached.
                built.config.networkDevices = []
                XCTAssertThrowsError(try VMFactory.assertIsolation(built.config, mode: mode))
            }
        }
    }

    /// #288: a dark App boots the guest with the `cchdark` tag so guestd writes settings.ini before
    /// Chromium starts; the tag reuses the read-only guest-bin share and never joins a maintenance boot.
    @MainActor func testDarkAppearanceBootsWithTheReadOnlyDarkMarker() async throws {
        let (paths, resources) = try fixture()
        try DataLayout.prepare(paths.root)
        let id = AccountID("test-vm")!
        try fm.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: paths.disk(id))
        _ = try VZEFIVariableStore(creatingVariableStoreAt: paths.efi(id))
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &sockets) == 0 else { return XCTFail("socketpair failed") }
        defer { for socket in sockets { close(socket) } }
        let before = try fm.contentsOfDirectory(atPath: paths.accountDir(id).path).sorted()

        for mode in NetworkMode.allCases {
            for (dir, scheme, maintenance, expected) in [(resources, GuestColorScheme.dark, false, true),
                                                         (resources, .light, false, false),
                                                         (nil, .dark, false, false)] as [(URL?, GuestColorScheme, Bool, Bool)] {
                let built = try VMFactory.buildConfiguration(.init(config: account(id, mode: mode), paths: paths, network: mode,
                    gatewayFD: mode == .hostDirect ? nil : sockets[1], displayPixels: CGSize(width: 1280, height: 800),
                    consoleLog: paths.root.appendingPathComponent("console.log"), guestBinDir: dir,
                    desktopMaintenance: maintenance, colorScheme: scheme))
                try VMFactory.assertIsolation(built.config, mode: mode)
                let dark = built.config.directorySharingDevices
                    .compactMap { $0 as? VZVirtioFileSystemDeviceConfiguration }.filter { $0.tag == VMFactory.darkMarkerTag }
                XCTAssertEqual(dark.count, expected ? 1 : 0, "\(mode) \(scheme)")
                if let share = dark.first?.share as? VZSingleDirectoryShare {
                    XCTAssertTrue(share.directory.isReadOnly)
                    XCTAssertEqual(share.directory.url, resources)
                }
            }
        }
        // A maintenance boot only ever carries cchbin.
        let maintenance = try VMFactory.buildConfiguration(.init(config: account(id, mode: .offline), paths: paths, network: .offline,
            gatewayFD: nil, displayPixels: CGSize(width: 1280, height: 800),
            consoleLog: paths.root.appendingPathComponent("console.log"), guestBinDir: resources,
            desktopMaintenance: true, colorScheme: .dark))
        XCTAssertEqual(maintenance.config.directorySharingDevices.compactMap { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag }, ["cchbin"])
        let after = try fm.contentsOfDirectory(atPath: paths.accountDir(id).path).filter { $0 != VMFactory.natMarkerDirectoryName }
        XCTAssertEqual(after.sorted(), before, "no dark marker directory on disk")
    }

    @MainActor func testPingWithAndWithoutBuildConfirmsGuestStartup() async throws {
        let (paths, _) = try fixture()
        let store = AccountStore(paths: paths)
        let rt = AccountRuntime(config: account(AccountID("test-vm")!, mode: .offline), store: store)
        defer { rt.teardown(error: nil) }

        let build = String(repeating: "a", count: 40)
        var old: UUID?
        for expected in [build, nil] {
            let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            if let old { rt.confirmGuestPing(for: old, body: ["build": .string("stale")]) }
            XCTAssertNil(rt.guestBuild)
            XCTAssertTrue(rt.awaitingGuestStartup)
            var body: GuestChannel.Body = ["gui_ready": .bool(true)]
            if let expected { body["build"] = .string(expected) }
            rt.confirmGuestPing(for: instance, body: body)
            XCTAssertEqual(rt.guestBuild, expected)
            XCTAssertTrue(rt.guiReady)
            XCTAssertFalse(rt.awaitingGuestStartup)
            old = instance
        }
    }

    private func account(_ id: AccountID, mode: NetworkMode) -> AccountConfig {
        AccountConfig(id: id, displayName: "fixture", macAddress: "02:00:00:00:00:01",
                      cpus: 2, memoryMiB: 2048, network: mode, proxy: nil, machineIdB64: "")
    }
}
