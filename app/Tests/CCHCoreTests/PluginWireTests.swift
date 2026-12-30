import CCHCore
import Foundation
import XCTest

final class PluginWireTests: XCTestCase {
    let boot = String(repeating: "a", count: 32)
    let instance = String(repeating: "b", count: 32)
    let plugin = "hello-http"

    func testListAndAccountSelectionWire() throws {
        let selection = PluginAccountSelection(accountFlag: "hello-http", envAccount: "hello-http-two")
        let command = ControlRequest.pluginOn(plugin, selection)
        XCTAssertEqual(try ControlRequest.parse(command.line()).get(), command)
        XCTAssertEqual(try ControlRequest.parse(Data(#"{"cmd":"plugin_list"}"#.utf8)).get(), .pluginList)
        XCTAssertThrowsError(try ControlRequest.parse(Data(#"{"cmd":"plugin_ls"}"#.utf8)).get())
        XCTAssertEqual(try ControlRequest.parse(Data(#"{"cmd":"plugin_on","plugin":"hello-http","env_account":null}"#.utf8)).get(),
                       .pluginOn(plugin, .init()))
        XCTAssertThrowsError(try ControlRequest.parse(Data(#"{"cmd":"plugin_on","plugin":"hello-http","account_flag":null,"account_flag":"hello-http"}"#.utf8)).get())

        let first = try XCTUnwrap(AccountID("hello-http"))
        let second = try XCTUnwrap(AccountID("hello-http-two"))
        XCTAssertEqual(try selection.resolve(accounts: [first, second], defaultAccount: second), first)
        XCTAssertThrowsError(try selection.resolve(accounts: [second], defaultAccount: second)) {
            XCTAssertEqual($0 as? PluginControlError, .notFound)
        }
        XCTAssertEqual(try PluginAccountSelection(envAccount: second.rawValue)
            .resolve(accounts: [first, second], defaultAccount: first), second)
        XCTAssertThrowsError(try PluginAccountSelection().resolve(accounts: [first, second], defaultAccount: nil)) {
            XCTAssertEqual($0 as? PluginControlError, .accountAmbiguous)
        }
    }

    func testPluginRemovalWireDistinguishesPartialFromComplete() throws {
        let account = try XCTUnwrap(AccountID("hello-http"))
        let second = try XCTUnwrap(AccountID("hello-http-two"))
        let partial = ControlResponse.pluginRemoved(plugin, pendingAccounts: [second, account, second])
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: partial) as? [String: Any])
        XCTAssertEqual(Set(wire.keys), ["ok", "plugin", "pending_accounts"])
        let parsed = try XCTUnwrap(ControlResponse.parse(partial))
        XCTAssertTrue(parsed.ok)
        XCTAssertEqual(parsed.plugin, plugin)
        XCTAssertEqual(parsed.pendingAccounts, [account, second])
        XCTAssertNil(ControlResponse.parse(ControlResponse.pluginRemoved(plugin, pendingAccounts: []))?.pendingAccounts)
        XCTAssertNil(ControlResponse.parse(Data(#"{"ok":true,"plugin":"hello-http","pending_accounts":[]}"#.utf8)))
    }

    func testSyncProofRequiresCurrentBootGenerationCleanSweepAndExplicitResult() throws {
        let sync = GuestPluginProtocol.Sync(bootID: boot, generation: 7, items: [], stopIDs: [plugin])
        let line = try GuestProtocol.Request.pluginSync(sync).line(id: "1")
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(sent["stop_ids"] as? [String], [plugin])
        XCTAssertEqual(sent["sync_generation"] as? Int, 7)

        var result: [String: SendableJSON] = [
            "guestd_boot_id": .string(boot), "sync_generation": .unsigned(7), "forward_ready": .bool(true),
            "plugin_sweep_state": .string("sweeping"),
            "results": .array([.object(["id": .string(plugin), "state": .string("absent")])])
        ]
        XCTAssertEqual(sync.response(result)?.provesStopped(plugin), false)
        result["plugin_sweep_state"] = .string("clean")
        XCTAssertEqual(sync.response(result)?.provesStopped(plugin), true)
        result["sync_generation"] = .unsigned(6)
        XCTAssertNil(sync.response(result))
        result["sync_generation"] = .unsigned(7)
        result["results"] = .array([])
        XCTAssertNil(sync.response(result))
        let allStopped = GuestPluginProtocol.Sync(bootID: boot, generation: 7, items: [])
        XCTAssertEqual(allStopped.response(result)?.provesEmpty, true)
        result["results"] = .array([.object(["id": .string(plugin), "state": .string("failed"), "code": .string("stop_timeout")])])
        XCTAssertEqual(allStopped.response(result)?.provesEmpty, false)
        result["results"] = .array([])
        result.removeValue(forKey: "plugin_sweep_state")
        XCTAssertEqual(allStopped.response(result)?.provesEmpty, false)
    }

    func test1028HandshakeAndGuestEvents() throws {
        let handshake = GuestPluginProtocol.Handshake(bootID: boot, generation: UInt64.max, pluginID: plugin, instanceID: instance)
        let line = try handshake.line()
        XCTAssertLessThanOrEqual(line.count, 1024)
        XCTAssertEqual(line.last, 10)
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["v", "guestd_boot_id", "sync_generation", "plugin_id", "instance_id"])
        XCTAssertEqual(sent["instance_id"] as? String, instance)
        XCTAssertTrue(GuestPluginProtocol.Handshake.acceptsReply(Data(#"{"ok":true}"#.utf8)))
        XCTAssertFalse(GuestPluginProtocol.Handshake.acceptsReply(Data(#"{"ok":true,"ok":true}"#.utf8)))
        XCTAssertFalse(GuestPluginProtocol.Handshake.acceptsReply(Data(#"{"ok":1}"#.utf8)))

        let event = #"{"event":"plugin_state","guestd_boot_id":"\#(boot)","sync_generation":7,"id":"\#(plugin)","state":"running","instance_id":"\#(instance)"}"#
        guard case .event(.pluginState(let receivedBoot, let generation, let status))? =
            GuestProtocol.decode(line: Data(event.utf8)) else { return XCTFail("Expected plugin_state") }
        XCTAssertEqual(receivedBoot, boot)
        XCTAssertEqual(generation, 7)
        XCTAssertEqual(status.instanceID, instance)
    }

    /// HR-3: Guest plugin protocol and control protocol enforce 27-byte plugin ID cap while allowing 32-byte account IDs.
    func testPluginProtocolEnforces27BytePluginIDLimit() throws {
        let valid27 = String(repeating: "p", count: 27)
        let invalid28 = String(repeating: "p", count: 28)
        let account32 = String(repeating: "a", count: 32)
        let digest = String(repeating: "0", count: 64)

        XCTAssertNoThrow(try GuestPluginProtocol.Handshake(bootID: boot, generation: 1, pluginID: valid27, instanceID: instance).line())
        XCTAssertThrowsError(try GuestPluginProtocol.Handshake(bootID: boot, generation: 1, pluginID: invalid28, instanceID: instance).line())

        let validSync = GuestPluginProtocol.Sync(
            bootID: boot, generation: 1,
            items: [.init(id: valid27, version: "0.1.0", sha256: digest, treeSHA256: digest, entry: "bin/p", enabled: true)],
            stopIDs: []
        )
        XCTAssertNoThrow(try GuestProtocol.Request.pluginSync(validSync).line(id: "1"))

        let badItemSync = GuestPluginProtocol.Sync(
            bootID: boot, generation: 1,
            items: [.init(id: invalid28, version: "0.1.0", sha256: digest, treeSHA256: digest, entry: "bin/p", enabled: true)],
            stopIDs: []
        )
        XCTAssertThrowsError(try GuestProtocol.Request.pluginSync(badItemSync).line(id: "1"))

        let badStopSync = GuestPluginProtocol.Sync(bootID: boot, generation: 1, items: [], stopIDs: [invalid28])
        XCTAssertThrowsError(try GuestProtocol.Request.pluginSync(badStopSync).line(id: "1"))

        let okControl = Data(#"{"cmd":"plugin_on","plugin":"\#(valid27)","account_flag":"\#(account32)"}"#.utf8)
        XCTAssertNoThrow(try ControlRequest.parse(okControl).get())
        let badControl = Data(#"{"cmd":"plugin_on","plugin":"\#(invalid28)","account_flag":"\#(account32)"}"#.utf8)
        XCTAssertThrowsError(try ControlRequest.parse(badControl).get())
    }
}

extension PluginWireTests {
    func testConsoleRequiresHostAndOnlyIdentifiesTheInstance() throws {
        typealias Web = GuestPluginProtocol.Web
        var ping: [String: SendableJSON] = ["guestd_boot_id": .string(boot)]
        for (caps, supported) in [(["plugin_web_v1"], false), (["plugin_host", "plugin_manage_v1"], false),
                                 (["plugin_host", "plugin_web_v1"], true)] {
            ping["capabilities"] = .array(caps.map(SendableJSON.string))
            XCTAssertEqual(GuestPluginProtocol.Peer(ping)?.supportsWeb, supported)
        }
        let req = Web(instanceID: instance)
        let obj = try JSONSerialization.jsonObject(with: req.line(id: "4"))
        XCTAssertEqual(obj as? [String: String], ["id": "4", "op": "plugin_web_open", "plugin_id": "magpie", "instance_id": instance])
        XCTAssertThrowsError(try req.line(id: "04"))
        XCTAssertThrowsError(try Web(instanceID: "other").line(id: "4"))
        XCTAssertNoThrow(try Web.decode(Data(#"{"id":"4","ok":true}"#.utf8), id: "4"))
        for invalid in [#"{"id":"4","ok":true,"url":"private"}"#, #"{"id":"4","ok":false,"ok":true}"#,
                        #"{"id":"5","ok":true}"#, #"{"id":"4","ok":1}"#] {
            XCTAssertThrowsError(try Web.decode(Data(invalid.utf8), id: "4"))
        }
        XCTAssertThrowsError(try Web.decode(Data(#"{"id":"4","ok":false,"code":"unsupported"}"#.utf8), id: "4")) {
            XCTAssertEqual($0 as? Web.Failure, .unsupported)
        }
    }
}
