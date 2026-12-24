import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class AttachV2HostTests: XCTestCase {
    private final class FenceEndpoint {
        typealias Reply = CheckedContinuation<GuestChannel.Body, Error>
        private(set) var requests: [GuestProtocol.Request] = []
        private var replies: [Int: Reply] = [:]

        func send(_ request: GuestProtocol.Request, _: TimeInterval) async throws -> GuestChannel.Body {
            try await withCheckedThrowingContinuation { reply in
                replies[requests.count] = reply
                requests.append(request)
            }
        }

        func ack(_ index: Int, wrongTransaction: Bool = false) {
            guard requests.indices.contains(index) else { return XCTFail("No pending fence request") }
            let boot: String, tx: String, generation: UInt64
            switch requests[index] {
            case .shareFenceBegin(let b, let t, let g), .shareFenceCommit(let b, let t, let g, _):
                (boot, tx, generation) = (b, t, g)
            default: return XCTFail("Not a fence request")
            }
            replies.removeValue(forKey: index)?.resume(returning: [
                "ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(wrongTransaction ? "wrong" : tx),
                "generation": .unsigned(generation),
            ])
        }

        func close() {
            for reply in replies.values { reply.resume(throwing: RuntimeError("fixture closed")) }
            replies.removeAll()
        }
    }

    private func peer(_ boot: String) -> ShareFenceCoordinator.Peer {
        .init(["guestd_boot_id": .string(boot), "capabilities": .array(AttachV2.baseCaps.map(SendableJSON.string) + [.string("share_fence")])])
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw RuntimeError("fixture deadline expired")
    }

    func testFenceRequiresMatchedBeginBeforeMountAndMatchedCommitBeforeAdmission() async throws {
        let endpoint = FenceEndpoint()
        var mounts: [Bool] = []
        let fence = ShareFenceCoordinator(retryDelay: 1_000_000, send: endpoint.send) { replacing in
            mounts.append(replacing)
            return [.init(shareName: "repo", requireNewInode: replacing, expectedBirthSeconds: 100, expectedBirthNanoseconds: 25)]
        }
        defer { fence.stopped(); endpoint.close() }
        fence.connected(peer("boot"))
        try await eventually { endpoint.requests.count == 1 }
        XCTAssertEqual(mounts, [])
        endpoint.ack(0)
        try await eventually { endpoint.requests.count == 2 }
        XCTAssertEqual(mounts, [false])
        XCTAssertNil(fence.committed)
        endpoint.ack(1)
        let initialReady = await fence.wait(timeout: 1) { fence.committed != nil }
        XCTAssertTrue(initialReady)
        let initial = try XCTUnwrap(fence.committed)
        fence.remount()
        XCTAssertNil(fence.committed)
        try await eventually { endpoint.requests.count == 3 }
        endpoint.ack(2, wrongTransaction: true)
        try await eventually { endpoint.requests.count == 4 }
        XCTAssertEqual(mounts, [false])
        endpoint.ack(3)
        try await eventually { endpoint.requests.count == 5 }
        guard case .shareFenceCommit(_, _, let generation, let shares) = endpoint.requests[4] else {
            return XCTFail("Expected commit after replacement")
        }
        XCTAssertGreaterThan(generation, initial.generation)
        XCTAssertEqual(mounts, [false, true])
        XCTAssertEqual(shares, [.init(shareName: "repo", requireNewInode: true,
                                      expectedBirthSeconds: 100, expectedBirthNanoseconds: 25)])
        endpoint.ack(4)
        let hotReady = await fence.wait(timeout: 1) { fence.committed?.generation == generation }
        XCTAssertTrue(hotReady)
    }

    func testDisconnectedAndSupersededCommitCannotPublishOldGeneration() async throws {
        let endpoint = FenceEndpoint()
        var mounts: [Bool] = []
        let fence = ShareFenceCoordinator(retryDelay: 1_000_000, send: endpoint.send) { replacing in
            mounts.append(replacing)
            return []
        }
        defer { fence.stopped(); endpoint.close() }
        fence.awaitingPing()
        fence.remount()
        XCTAssertEqual(mounts, [])
        fence.connected(peer("old"))
        try await eventually { endpoint.requests.count == 1 }
        endpoint.ack(0)
        try await eventually { endpoint.requests.count == 2 }
        fence.disconnected()
        fence.remount()
        endpoint.ack(1)
        XCTAssertNil(fence.committed)
        fence.connected(peer("new"))
        try await eventually { endpoint.requests.count == 3 }
        guard case .shareFenceBegin(let newBoot, _, _) = endpoint.requests[2] else { return XCTFail("Expected new begin") }
        XCTAssertEqual(newBoot, "new")
        endpoint.ack(2)
        try await eventually { endpoint.requests.count == 4 }
        fence.remount()
        endpoint.ack(3)
        try await eventually { endpoint.requests.count == 5 }
        XCTAssertNil(fence.committed)
        endpoint.ack(4)
        try await eventually { endpoint.requests.count == 6 }
        endpoint.ack(5)
        let ready = await fence.wait(timeout: 1) { fence.committed?.bootID == "new" }
        XCTAssertTrue(ready)
        XCTAssertEqual(mounts, [true, true, true])
    }

    func testExpectedSharesUsePinnedBirthTimeAndExcludeBackupMount() throws {
        try withRoot { root in
            let project = root.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let folder = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [])
            let pin = try FolderPolicy.pin(folder, dataRoot: root.appendingPathComponent("data").path)
            let shares = try XCTUnwrap(AccountRuntime.expectedShares(
                for: ["project": pin, AccountBackupCoordinator.transferShareName: pin], replaced: true))
            var identity = stat()
            XCTAssertEqual(fstat(pin.fd, &identity), 0)
            XCTAssertEqual(shares, [.init(shareName: "project", requireNewInode: true,
                                          expectedBirthSeconds: Int64(identity.st_birthtimespec.tv_sec),
                                          expectedBirthNanoseconds: UInt32(identity.st_birthtimespec.tv_nsec))])
        }
    }

    func testHandshakeRejectsOldGuestMissingCapsAndWrongBoot() throws {
        let open = PTYFrame.Open2(cols: 0, rows: 0, cmd: ["cat"], tty: false, stdin: .null,
                                  cwd: .hostPath(shareName: "repo", relativeComponents: [], guestdBootID: "boot", generation: 1),
                                  requiredCaps: ["open2", "require_cgroup_reap"])
        let encoder = JSONEncoder()
        let cases: [(PTYFrame, String)] = [
            (PTYFrame(.error, Data(#"{"message":"expected open frame"}"#.utf8)), "unsupported"),
            (PTYFrame(.opened, try encoder.encode(PTYFrame.Opened(caps: ["open2"], cgroupReap: true, guestdBootID: "boot"))),
             "unsupported"),
            (PTYFrame(.opened, try encoder.encode(PTYFrame.Opened(caps: open.requiredCaps, cgroupReap: false, guestdBootID: "boot"))),
             "unsupported"),
            (PTYFrame(.opened, try encoder.encode(PTYFrame.Opened(caps: open.requiredCaps, cgroupReap: true, guestdBootID: "old"))),
             "cwd_unavailable"),
        ]
        for (frame, code) in cases {
            let (app, guest) = try pair()
            defer { close(app); close(guest) }
            XCTAssertTrue(writeBytes(guest, frame.encoded()))
            guard case .failure(let refusal) = PTYHandshake.run(fd: app, open: open, timeout: 1) else {
                return XCTFail("Admitted incompatible peer")
            }
            XCTAssertEqual(refusal.code, code)
        }
    }

    func testOpen2PreReadAndPartialTailReachClientAndPauseKeepsBridge() async throws {
        for tty in [false, true] {
            try await withBridge(tty: tty) { runtime, _, cli, guest, open in
                let request = try Self.frame(guest)
                XCTAssertEqual(try request.decode(PTYFrame.Open2.self), open)
                let payload = Data("before\u{1b}]52;c;letters\u{7}after".utf8)
                let window = PTYFrame(.window, Data(#"{"bytes":262144}"#.utf8))
                let opened = PTYFrame(.opened, try JSONEncoder().encode(
                    PTYFrame.Opened(caps: open.requiredCaps, cgroupReap: false, guestdBootID: "boot")))
                let data = PTYFrame.data(payload).encoded()
                runtime.requireExitConfirmation(expected: "fixture", observed: "fixture-changed")
                XCTAssertTrue(writeBytes(guest, opened.encoded() + window.encoded() + data.prefix(7)))
                let returned = Task.detached {
                    let response = try Self.line(cli)
                    let first = try Self.frame(cli)
                    let second = try Self.frame(cli)
                    return (response, first, second)
                }
                XCTAssertTrue(writeBytes(guest, data.dropFirst(7)))
                let (response, first, second) = try await returned.value
                XCTAssertTrue(ControlResponse.parse(response)?.ok == true)
                XCTAssertEqual(first, window)
                XCTAssertEqual(second, .data(tty ? Data("beforeafter".utf8) : payload))
                XCTAssertEqual(runtime.externalSessions, 1)
                runtime.closeAdmission()
                try await eventually { runtime.externalSessions == 0 }
            }
        }
    }

    func testWaitingOpenedCancelledByStopExclusiveOperationAndDrain() async throws {
        for trigger in ["stop", "exclusive", "drain", "shutdownAdmission"] {
            try await withBridge(tty: false) { runtime, server, cli, guest, _ in
                XCTAssertEqual(try Self.frame(guest).kind, .open2)
                let drained = expectation(description: trigger)
                switch trigger {
                case "stop": XCTAssertTrue(runtime.stop()); drained.fulfill()
                case "exclusive": XCTAssertNotNil(runtime.beginOperation(.exportBackup)); drained.fulfill()
                case "drain": server.drainForShutdown { drained.fulfill() }
                default: runtime.closeAdmission(); drained.fulfill()
                }
                let reply = try await Task.detached { try Self.line(cli) }.value
                XCTAssertEqual(ControlResponse.parse(reply)?.code, "busy")
                let count = try await Task.detached { try Self.readSome(guest, max: 1).count }.value
                XCTAssertEqual(count, 0)
                await fulfillment(of: [drained], timeout: 2)
                XCTAssertEqual(runtime.externalSessions, 0)
            }
        }
    }

    func testBootIDChangeCancelsPendingWhileGatewayRebindKeepsIt() async throws {
        try await withBridge(tty: false) { runtime, _, cli, guest, _ in
            XCTAssertEqual(try Self.frame(guest).kind, .open2)
            let instance = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
            runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }) {}
            runtime.confirmGuestPing(for: instance, body: ["guestd_boot_id": .string("first")])
            let bind = try XCTUnwrap(runtime.beginOperation(.bind))
            XCTAssertEqual(runtime.externalSessions, 1)
            runtime.finishOperation(bind)
            runtime.confirmGuestPing(for: instance, body: ["guestd_boot_id": .string("second")])
            let reply = try await Task.detached { try Self.line(cli) }.value
            XCTAssertEqual(ControlResponse.parse(reply)?.code, "busy")
            XCTAssertEqual(runtime.externalSessions, 0)
        }
    }

    func testLowSpaceBindingRefusalKeepsTheLiveExternalSession() async throws {
        try await withBridge(tty: true, network: .hostDirect) { runtime, _, cli, guest, open in
            XCTAssertEqual(try Self.frame(guest).kind, .open2)
            let instance = runtime.beginStartAttempt(mode: .hostDirect, bootLabel: nil, completion: nil)
            runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }) {}
            let opened = PTYFrame(.opened, try JSONEncoder().encode(
                PTYFrame.Opened(caps: open.requiredCaps, cgroupReap: false, guestdBootID: "boot")))
            XCTAssertTrue(writeBytes(guest, opened.encoded()))
            let reply = try await Task.detached { try Self.line(cli) }.value
            XCTAssertTrue(ControlResponse.parse(reply)?.ok == true)

            let original = runtime.config
            let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
            runtime.store.availableBytes = { _ in HostDiskSpaceGuard.criticalBytes - 1 }
            XCTAssertTrue(runtime.willRestartWhenApplyingNode)
            XCTAssertThrowsError(try runtime.applyNewNode(secret: secret, node: NodeURI.parse(secret.exit).get(), probe: nil)) {
                XCTAssertEqual(String(describing: $0), HostDiskSpaceGuard.maintenanceRefusal)
            }
            XCTAssertEqual(runtime.externalSessions, 1)
            XCTAssertEqual(runtime.vmState, .running)
            XCTAssertEqual(runtime.bootedMode, .hostDirect)
            XCTAssertEqual(runtime.config, original)
            XCTAssertFalse(runtime.store.isFixedNodeLocked(runtime.id))
            XCTAssertNil(runtime.operation)
            XCTAssertNil(runtime.lifecycleRefusal)

            let output = PTYFrame.data(Data("still here".utf8)), input = PTYFrame.data(Data("pwd\r".utf8))
            XCTAssertTrue(writeBytes(guest, output.encoded()))
            XCTAssertTrue(writeBytes(cli, input.encoded()))
            let (toClient, toGuest) = try await Task.detached { (try Self.frame(cli), try Self.frame(guest)) }.value
            XCTAssertEqual(toClient, output)
            XCTAssertEqual(toGuest, input)
        }
    }

    private func withBridge(tty: Bool, network: NetworkMode = .offline, _ work: (AccountRuntime, ControlServer, Int32, Int32, PTYFrame.Open2) async throws -> Void) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let account = AccountID("fixture")!
        try store.save(AccountConfig(id: account, displayName: "fixture", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: network, proxy: nil, machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        let runtime = try XCTUnwrap(model.runtime(account))
        let server = ControlServer(path: paths.controlSocket, model: model)
        defer { server.stop() }
        let (client, cli) = try pair()
        let (guestFD, guest) = try pair()
        defer { close(cli); close(guest) }
        let pending = server.reserveSession(client, runtime, strict: true)
        pending.connection = ControlServer.GuestSocket(guestFD, release: { close(guestFD) })
        let open = PTYFrame.Open2(cols: 80, rows: 24, cmd: ["cat"], tty: tty, stdin: tty ? nil : .null,
                                  cwd: .guestHome, requiredCaps: AttachV2.baseCaps)
        server.negotiate(pending, open: open, shown: nil, notice: nil, instance: nil)
        try await work(runtime, server, cli, guest, open)
    }

    private func withRoot(_ work: (URL) throws -> Void) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try work(root)
    }

    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/tmp/cch-attach-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    private func pair() throws -> (Int32, Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.ENOTSOCK) }
        for fd in fds { _ = fcntl(fd, F_SETNOSIGPIPE, 1) }
        return (fds[0], fds[1])
    }

    private func writeBytes(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in Darwin.write(fd, bytes.baseAddress, bytes.count) == bytes.count }
    }

    nonisolated private static func readSome(_ fd: Int32, max: Int) throws -> Data {
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pollFD, 1, 2000) > 0 else { throw POSIXError(.ETIMEDOUT) }
        var bytes = [UInt8](repeating: 0, count: max)
        let count = read(fd, &bytes, max)
        guard count >= 0 else { throw POSIXError(.EIO) }
        return Data(bytes.prefix(count))
    }

    nonisolated private static func frame(_ fd: Int32) throws -> PTYFrame {
        var decoder = PTYFrameDecoder()
        while let byte = try readSome(fd, max: 1).first {
            if let frame = try decoder.feed(Data([byte])).first { return frame }
        }
        throw POSIXError(.EIO)
    }

    nonisolated private static func line(_ fd: Int32) throws -> Data {
        var data = Data()
        while let byte = try readSome(fd, max: 1).first {
            if byte == 10 { return data }
            data.append(byte)
        }
        throw POSIXError(.EIO)
    }
}
