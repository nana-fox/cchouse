import CCHCLI
import CCHCore
import CryptoKit
import Darwin
import XCTest

final class ControlSocketTests: XCTestCase {
    func testPluginListDistinguishesLegacyRecordFromVerifiedForwarding() throws {
        try withSocketRoot { root in
            func output(_ details: [String: Any]) throws -> String {
                let row = details.merging(["account": "fixture", "enabled": true]) { a, _ in a }
                let reply = ControlResponse.ok(["plugins": [[
                    "id": "hello-http", "name": "Hello HTTP", "version": "0.1.0",
                    "source": "local", "state": "installed", "accounts": [row],
                ]]])
                let result = try runPlugin(root, ["plugin", "ls"], request: .pluginList, reply: reply)
                XCTAssertEqual(result.status, 0)
                return result.output
            }
            for state in ["waiting_vm", "running"] {
                let legacy = try output(["state": state, "active": true])
                XCTAssertFalse(legacy.contains("使用中"))
                XCTAssertTrue(legacy.contains("接入待核对"))
            }
            let stopped = try output(["state": "waiting_vm", "active": false, "ownership": "verified",
                                      "runtime_availability": "stopped"])
            XCTAssertTrue(stopped.contains("本机已配置 · 环境已关机，服务不可用"))
            let running = try output(["state": "running", "active": true, "ownership": "verified",
                                      "runtime_availability": "forwarding"])
            XCTAssertTrue(running.contains("本机已配置 · 服务可用"))
            let changed = try output(["state": "running", "active": false, "ownership": "partial",
                                      "runtime_availability": "forwarding"])
            XCTAssertTrue(changed.contains("本机设置部分变更，请核对"))
            XCTAssertFalse(changed.contains("使用中"))
        }
    }

    func testPluginListShowsAccountStatesWithoutConnectionSecrets() throws {
        try withSocketRoot { root in
            let secret = "fixture-secret"
            let reply = ControlResponse.ok(["token": secret, "plugins": [[
                "id": "hello-http", "name": "Hello HTTP", "version": "0.1.0", "source": "local", "state": "installed",
                "token": secret, "host": "127.0.0.1", "port": 43210,
                "accounts": [
                    ["account": "chosen", "enabled": true, "state": "running", "token": secret, "port": 43210],
                    ["account": "fixture", "enabled": false, "state": "stopped"],
                ],
            ]]])
            for name in ["plugin", "p"] {
                let result = try runPlugin(root, [name, "ls"], request: .pluginList, reply: reply)
                XCTAssertEqual(result.status, 0)
                for value in ["hello-http", "0.1.0", "本地", "已安装", "chosen", "运行中", "fixture", "未启动"] {
                    XCTAssertTrue(result.output.contains(value), result.output)
                }
                for value in [secret, "127.0.0.1", "43210", "  local", "  installed", "  running", "  stopped"] {
                    XCTAssertFalse((result.output + result.error).contains(value), result.output)
                }
            }
        }
    }

    func testPluginOnAndOffSendRawSelectionInOneRequest() throws {
        try withSocketRoot { root in
            let on = try runPlugin(root, ["p", "on", "hello-http", "-a", "chosen"],
                                   environment: ["CCH_ACCOUNT": "fixture"],
                                   request: .pluginOn("hello-http", .init(accountFlag: "chosen", envAccount: "fixture")),
                                   reply: ControlResponse.ok(["account": "chosen", "plugin": "hello-http",
                                                              "state": "waiting_vm", "host": "127.0.0.1",
                                                              "port": 43210, "listening": false]))
            XCTAssertEqual(on.status, 0)
            XCTAssertTrue(on.output.contains("127.0.0.1:43210"), on.output)
            XCTAssertTrue(on.output.contains("开机后启动"), on.output)
            XCTAssertFalse(on.output.contains("waiting_vm"), on.output)

            for (env, selection) in [("fixture", PluginAccountSelection(envAccount: "fixture")),
                                     ("", PluginAccountSelection())] {
                let off = try runPlugin(root, ["plugin", "off", "hello-http"],
                                        environment: ["CCH_ACCOUNT": env], request: .pluginOff("hello-http", selection),
                                        reply: ControlResponse.ok(["account": "fixture", "plugin": "hello-http",
                                                                   "state": "stopped"]))
                XCTAssertEqual(off.status, 0)
                XCTAssertTrue(off.output.contains("fixture"), off.output)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: CCHPaths(root: root).stateFile.path))
        }
    }

    func testPluginUsePreservesServerDiagnostics() throws {
        try withSocketRoot { root in
            for (code, message) in [("plugin_test_failed", "扩展没有可用模型，请先检查服务配置"),
                                    ("plugin_cancelled", "已取消测试"),
                                    ("plugin_not_allowed", "此扩展需要独立网络"),
                                    ("timeout", "测试超时，请检查扩展和网络")] {
                let result = try runPlugin(root, ["plugin", "use", "hello-http"],
                                           request: .pluginUse("hello-http", .init()),
                                           reply: ControlResponse.error(message, code: code))
                XCTAssertEqual(result.status, 1)
                XCTAssertTrue(result.output.isEmpty)
                XCTAssertTrue(result.error.contains("会发一条短消息，可能计费"))
                XCTAssertTrue(result.error.contains(message))
            }
        }
    }

    func testPluginUseForceSendsWildcardAndReportsTheBackup() throws {
        try withSocketRoot { root in
            let local = "http://127.0.0.1:3425"
            let forced = try runPlugin(root, ["plugin", "use", "hello-http", "--force", "-a", "chosen"],
                                       request: .pluginUse("hello-http", .init(accountFlag: "chosen"), replaceLoopback: "*"),
                                       reply: ControlResponse.ok(["account": "chosen", "plugin": "hello-http",
                                                                  "waiting_for_vm": false, "replaced_loopback": local]))
            XCTAssertEqual(forced.status, 0, forced.error)
            XCTAssertTrue(forced.error.contains("会发一条短消息，可能计费"))
            XCTAssertTrue(forced.output.contains("已备份原 ANTHROPIC_BASE_URL=\(local)"), forced.output)
            XCTAssertTrue(forced.output.contains("cch plugin unuse"), forced.output)

            let refusal = "~/.claude/settings.json 已设置 ANTHROPIC_BASE_URL=\(local)。如要备份并切换，请运行 cch plugin use hello-http -a chosen --force；停止使用时会自动还原。"
            let refused = try runPlugin(root, ["plugin", "use", "hello-http"], request: .pluginUse("hello-http", .init()),
                                        reply: ControlResponse.error(refusal, code: "state_write_failed"))
            XCTAssertEqual(refused.status, 1)
            XCTAssertTrue(refused.error.contains("--force"), refused.error)

            let stashed = try runPlugin(root, ["plugin", "use", "hello-http", "--force", "-a", "chosen"],
                                        request: .pluginUse("hello-http", .init(accountFlag: "chosen"), replaceLoopback: "*"),
                                        reply: ControlResponse.ok(["account": "chosen", "plugin": "hello-http", "waiting_for_vm": false,
                                                                   "replaced_loopback": local,
                                                                   "stashed_keys": ["ANTHROPIC_DEFAULT_OPUS_MODEL", "model"]]))
            XCTAssertEqual(stashed.status, 0, stashed.error)
            XCTAssertTrue(stashed.output.hasSuffix("""
            已备份原 ANTHROPIC_BASE_URL=\(local)，运行 cch plugin unuse 或停止使用时自动还原
            已暂存 2 项模型设置，停止使用时自动还原：ANTHROPIC_DEFAULT_OPUS_MODEL、model

            """), stashed.output)
            let unused = try runPlugin(root, ["plugin", "unuse"], request: .pluginUnuse,
                                       reply: ControlResponse.ok(["kept_keys": ["ANTHROPIC_AUTH_TOKEN", "model"]]))
            XCTAssertEqual(unused.status, 0, unused.error)
            XCTAssertTrue(unused.output.contains("已被手动修改，未还原：ANTHROPIC_AUTH_TOKEN、model"), unused.output)
        }
    }

    func testPluginAddSendsAnAbsoluteLocalPath() throws {
        try withSocketRoot { root in
            let absolute = root.path + "/hello-http.tar.gz"
            let resolved = try XCTUnwrap(realpath(root.path, nil))
            defer { free(resolved) }
            let cwd = String(cString: resolved)
            let reply = ControlResponse.ok(["plugin": "hello-http", "version": "0.1.0", "sha256": String(repeating: "a", count: 64)])
            for (argument, path) in [("hello-http.tar.gz", cwd + "/hello-http.tar.gz"),
                                     ("./hello-http.tar.gz", cwd + "/./hello-http.tar.gz"),
                                     (absolute, absolute)] {
                let result = try runPlugin(root, ["plugin", "add", argument], request: .pluginAdd(path: path), reply: reply)
                XCTAssertEqual(result.status, 0)
                XCTAssertTrue(result.output.contains("hello-http"), result.output)
            }
        }
    }

    func testPluginRemoveReportsPendingAccountsAsPartialSuccess() throws {
        try withSocketRoot { root in
            for accounts in [[], ["chosen", "fixture"].compactMap(AccountID.init)] {
                let result = try runPlugin(root, ["p", "rm", "hello-http"], request: .pluginRemove("hello-http"),
                                           reply: ControlResponse.pluginRemoved("hello-http", pendingAccounts: accounts))
                XCTAssertEqual(result.status, 0)
                let text = result.output + result.error
                if accounts.isEmpty {
                    XCTAssertTrue(text.contains("已卸载"), text)
                } else {
                    for value in ["正在移除", "chosen", "fixture", "修复"] { XCTAssertTrue(text.contains(value), text) }
                    XCTAssertFalse(text.contains("已卸载"), text)
                }
            }
        }
    }

    func testPluginParameterErrorsExitTwoBeforeIPC() throws {
        try withSocketRoot { root in
            let cases = [
                ["ls", "hello-http"], ["ls", "-a", "chosen"], ["on"], ["off", "-a", "chosen"],
                ["on", "hello-http", "-a"], ["off", "hello-http", "-a", "Bad"], ["on", "hello-http", "-a", ""],
                ["off", "hello-http", "-a", "chosen", "-a", "fixture"], ["on", "hello-http", "--account", "chosen"],
                ["add"], ["add", ""], ["add", "--remote"], ["add", "hello-http.tar.gz", "-a", "chosen"],
                ["add", "/" + String(repeating: "a", count: 4095)],
                ["rm"], ["rm", "hello-http", "-a", "chosen"], ["rm", "Bad"],
                ["on", "hello-http", "--force"], ["use", "hello-http", "--force", "--force"],
                ["use", "hello-http", "-a", "chosen", "--force", "-a", "fixture"], ["use", "hello-http", "--forced"],
            ]
            for args in cases {
                let result = try capture(process(root, ["plugin"] + args))
                XCTAssertEqual(result.status, 2, "\(args): \(result.error)")
                XCTAssertTrue(result.error.contains("用法"), result.error)
            }
            let result = try capture(process(root, ["p", "on", "hello-http", "-a", "chosen"],
                                             environment: ["CCH_ACCOUNT": "Invalid Environment Value"]))
            XCTAssertEqual(result.status, 2)
            XCTAssertTrue(result.error.contains("CCH_ACCOUNT"), result.error)
            XCTAssertFalse(result.error.contains("Invalid Environment Value"))
        }
    }

    func testPluginHostAndIPCErrorsUseContractExitCodes() throws {
        try withSocketRoot { root in
            let args = ["plugin", "on", "hello-http"]
            let request = ControlRequest.pluginOn("hello-http", .init())
            let unavailable = try capture(process(root, args))
            XCTAssertEqual(unavailable.status, 1)

            let ambiguous = try runPlugin(root, args, request: request,
                                          reply: ControlResponse.error("请指定环境", code: "account_ambiguous",
                                                                       extra: ["extra": ["accounts": ["chosen", "fixture"]]]))
            XCTAssertEqual(ambiguous.status, 2)
            for value in ["-a", "chosen", "fixture"] { XCTAssertTrue(ambiguous.error.contains(value), ambiguous.error) }

            let missing = try runPlugin(root, args, request: request,
                                        reply: ControlResponse.error("扩展未安装", code: "plugin_not_found"))
            XCTAssertEqual(missing.status, 1)
            XCTAssertTrue(missing.error.contains("扩展未安装"), missing.error)

            let closed = try runPlugin(root, args, request: request, reply: nil)
            XCTAssertEqual(closed.status, 1)
        }
    }

    func testUnavailableSocketsDoNotHidePermissionDenied() throws {
        guard geteuid() != 0 else { throw XCTSkip("Root bypasses directory search permissions") }
        try withSocketRoot { root in
            let blocked = root.appendingPathComponent("blocked")
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            XCTAssertEqual(chmod(blocked.path, 0), 0)
            defer { chmod(blocked.path, 0o700) }
            let denied = blocked.appendingPathComponent("control.sock").path
            let stale = root.appendingPathComponent("stale.sock").path
            close(try bindSocket(stale))
            let missing = root.appendingPathComponent("missing.sock").path
            for unavailable in [stale, missing] {
                XCTAssertThrowsError(try ControlConnection.open(candidates: [denied, unavailable]), unavailable) { error in
                    guard case ClientError.io(let message) = error else { return XCTFail("Expected EACCES, got \(error)") }
                    XCTAssertTrue(message.contains(String(cString: strerror(EACCES))), message)
                }
            }
        }
    }

    func testStaleAndMissingSocketsReportNotRunning() throws {
        try withSocketRoot { root in
            let stale = root.appendingPathComponent("stale.sock").path
            close(try bindSocket(stale))
            let missing = root.appendingPathComponent("missing.sock").path
            for unavailable in [stale, missing] {
                XCTAssertThrowsError(try ControlConnection.open(candidates: [unavailable]), unavailable) { error in
                    guard case ClientError.notRunning = error else { return XCTFail("Expected notRunning, got \(error)") }
                }
            }
        }
    }

    func testMissingSocketDoesNotHidePeerMismatch() throws {
        try withSocketRoot { root in
            let wrongPeer = root.appendingPathComponent("peer.sock").path
            let listener = try bindSocket(wrongPeer)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 1), 0)
            let missing = root.appendingPathComponent("missing.sock").path
            XCTAssertThrowsError(try ControlConnection.open(candidates: [wrongPeer, missing], expectedPeerPID: getpid() + 1)) { error in
                guard case ClientError.io(let message) = error else { return XCTFail("Expected peer mismatch, got \(error)") }
                XCTAssertFalse(message.contains("control.sock"), message)
                XCTAssertFalse(message.contains("candidate App"), message)
                XCTAssertTrue(message.contains("cchouse.app"), message)
            }
            XCTAssertFalse(ClientError.notRunning.description.contains("control.sock"))
            XCTAssertTrue(ClientError.notRunning.description.contains("cchouse.app"))
        }
    }

    func testWaitUntilRunningRetriesNotRunningAndFailsFastOnFatalError() throws {
        var attempts = 0
        var slept: [useconds_t] = []
        let connected = try ControlConnection.waitUntilRunning(
            attempts: 10,
            intervalMicroseconds: 1000,
            sleep: { slept.append($0) }
        ) {
            attempts += 1
            if attempts < 3 { throw ClientError.notRunning }
            return "ok"
        }
        XCTAssertEqual(connected, "ok")
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(slept, [1000, 1000, 1000])

        var exhausted = 0
        let timedOut: String? = try ControlConnection.waitUntilRunning(
            attempts: 4,
            intervalMicroseconds: 500,
            sleep: { _ in }
        ) {
            exhausted += 1
            throw ClientError.notRunning
        }
        XCTAssertNil(timedOut)
        XCTAssertEqual(exhausted, 4)

        var fatalAttempts = 0
        XCTAssertThrowsError(try ControlConnection.waitUntilRunning(
            attempts: 60,
            intervalMicroseconds: 250_000,
            sleep: { _ in }
        ) { () -> String in
            fatalAttempts += 1
            throw ClientError.io("permission denied")
        }) { error in
            guard case ClientError.io(let message) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(message, "permission denied")
        }
        XCTAssertEqual(fatalAttempts, 1)
    }

    func testCLIFastFailsOnIncompatibleDataLayoutWithoutWaiting() throws {
        try withSocketRoot { root in
            try Data("99\n".utf8).write(to: root.appendingPathComponent(DataLayout.markerName))
            let proc = Process()
            proc.executableURL = executable
            proc.arguments = ["start", "demo"]
            proc.currentDirectoryURL = root
            proc.environment = ["CCHOUSE_HOME": root.path, "CCH_BACKGROUND": "1"]
            proc.standardInput = FileHandle.nullDevice

            let started = DispatchTime.now().uptimeNanoseconds
            let result = try capture(proc)
            let elapsed = DispatchTime.now().uptimeNanoseconds - started

            XCTAssertEqual(result.status, 1)
            XCTAssertLessThan(elapsed, 3_000_000_000, "CLI waited instead of fast-failing on incompatible layout")
            XCTAssertTrue(result.error.contains("布局版本"), result.error)
            XCTAssertTrue(result.error.contains("99"), result.error)
        }
    }

    func testPluginHelpVersionAndCCHTTYBypassEndToEnd() throws {
        try withSocketRoot { root in
            for args in [["plugin"], ["p"], ["plugin", "--help"], ["plugin", "-h"], ["plugin", "help"],
                         ["p", "--help"], ["plugin", "ls", "--help"], ["list", "--help"], ["--help"]] {
                let result = try capture(process(root, args, environment: ["CCH_TTY": "bad"]))
                XCTAssertEqual(result.status, 0, "\(args): \(result.error)")
                XCTAssertTrue(result.output.contains("用法"), "\(args): \(result.output)")
            }
            for args in [["--version"], ["-v"]] {
                let result = try capture(process(root, args, environment: ["CCH_TTY": "bad"]))
                XCTAssertEqual(result.status, 0, "\(args): \(result.error)")
                XCTAssertTrue(result.output.hasPrefix("cch "), "\(args): \(result.output)")
            }
            let unknown = try capture(process(root, ["plugin", "bogus"]))
            XCTAssertEqual(unknown.status, 2)
            XCTAssertTrue(unknown.error.contains("未知的扩展子命令"), unknown.error)
            XCTAssertFalse(unknown.error.contains("环境不存在"), unknown.error)
        }
    }

    func testLongSocketPathReportsLimitAndAllowsClaudeVersionCacheFallback() throws {
        let base = URL(fileURLWithPath: "/tmp/cch-long-\(UUID().uuidString)")
        let longRoot = base
            .appendingPathComponent(String(repeating: "a", count: 45), isDirectory: true)
            .appendingPathComponent(String(repeating: "b", count: 45), isDirectory: true)
        try FileManager.default.createDirectory(at: longRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let paths = CCHPaths(root: longRoot)
        XCTAssertGreaterThanOrEqual(paths.controlSocket.path.utf8.count, 104)

        XCTAssertThrowsError(try ControlConnection(path: paths.controlSocket.path)) { error in
            guard case ClientError.socketPathTooLong(let path, let bytes, let limit) = error else {
                return XCTFail("Expected socketPathTooLong, got \(error)")
            }
            XCTAssertEqual(path, paths.controlSocket.path)
            XCTAssertGreaterThanOrEqual(bytes, 104)
            XCTAssertEqual(limit, 104)
            XCTAssertTrue(error.localizedDescription.contains("104") || "\(error)".contains("104"), "\(error)")
            XCTAssertTrue("\(error)".contains(paths.controlSocket.path), "\(error)")
        }

        // Non-version-probe command reports the 104-byte limit cleanly.
        let listResult = try capture(process(longRoot, ["list"]))
        XCTAssertEqual(listResult.status, 1)
        XCTAssertTrue(listResult.error.contains("104"), listResult.error)
        XCTAssertTrue(listResult.error.contains(paths.controlSocket.path), listResult.error)

        // Verified Claude Code cache still works for `cch claude --version`.
        let version = "2.1.408"
        let dir = paths.claudeVersionsDir.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
        let payload = Data([9, 8, 7])
        let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        try payload.write(to: dir.appendingPathComponent("claude"))
        try JSONEncoder().encode(ClaudeCacheReceipt(checksum: checksum, size: Int64(payload.count)))
            .write(to: dir.appendingPathComponent("manifest.json"))

        let verResult = try capture(process(longRoot, ["claude", "--version"]))
        XCTAssertEqual(verResult.status, 0, verResult.error)
        XCTAssertEqual(verResult.output, "\(version) (Claude Code)\n")
    }

    func testLongSymlinkToShortRunDirConnectsSuccessfully() throws {
        try withSocketRoot { shortRoot in
            let paths = CCHPaths(root: shortRoot)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 2), 0)

            let base = URL(fileURLWithPath: "/tmp/cch-link-\(UUID().uuidString)")
            let longParent = base
                .appendingPathComponent(String(repeating: "x", count: 45), isDirectory: true)
                .appendingPathComponent(String(repeating: "y", count: 45), isDirectory: true)
            try FileManager.default.createDirectory(at: longParent, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: base) }
            let symlinkHome = longParent.appendingPathComponent("home")
            try FileManager.default.createSymbolicLink(at: symlinkHome, withDestinationURL: shortRoot)
            let longSocketPath = CCHPaths(root: symlinkHome).controlSocket.path
            XCTAssertGreaterThanOrEqual(longSocketPath.utf8.count, 104)

            XCTAssertNoThrow(try ControlConnection(path: longSocketPath, expectedPeerPID: getpid()))
        }
    }

    func testListCommandMarksDefaultAccount() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 4), 0)
            let accounts = [
                AccountSummary(id: "work", displayName: "工作号", state: .online),
                AccountSummary(id: "lab", displayName: "lab", state: .offline),
            ]
            let result = try capture(process(root, ["list"], environment: ["CCH_TTY": "bad"])) {
                let p1 = try acceptPeer(listener)
                defer { close(p1) }
                XCTAssertEqual(try receiveRequest(p1), .list)
                XCTAssertTrue(IO.writeAll(p1, ControlResponse.list(accounts)))

                let p2 = try acceptPeer(listener)
                defer { close(p2) }
                XCTAssertEqual(try receiveRequest(p2), .getDefault)
                XCTAssertTrue(IO.writeAll(p2, ControlResponse.defaultAccount(accounts[0], accountCount: 2)))
            }
            XCTAssertEqual(result.status, 0, result.error)
            XCTAssertEqual(result.output, "work  在线  工作号（默认）\nlab   离线\n")
        }
    }

    func testPluginAddDistinguishesMissingDirectoryAndBadArchive() throws {
        try withSocketRoot { root in
            let subdir = root.appendingPathComponent("a-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)
            let badArchive = root.appendingPathComponent("bad.tar.gz")
            try Data("not a valid gzip archive".utf8).write(to: badArchive)
            let missing = root.appendingPathComponent("missing.tar.gz")

            let missingRes = try runPlugin(root, ["plugin", "add", missing.path],
                                           request: .pluginAdd(path: missing.path),
                                           reply: ControlResponse.error("扩展包无效", code: "plugin_invalid"))
            XCTAssertEqual(missingRes.status, 1)
            XCTAssertTrue(missingRes.error.contains("找不到"), missingRes.error)

            let dirRes = try runPlugin(root, ["plugin", "add", subdir.path],
                                       request: .pluginAdd(path: subdir.path),
                                       reply: ControlResponse.error("扩展包无效", code: "plugin_invalid"))
            XCTAssertEqual(dirRes.status, 1)
            XCTAssertTrue(dirRes.error.contains("文件夹"), dirRes.error)

            let badRes = try runPlugin(root, ["plugin", "add", badArchive.path],
                                       request: .pluginAdd(path: badArchive.path),
                                       reply: ControlResponse.error("扩展包无效", code: "plugin_invalid"))
            XCTAssertEqual(badRes.status, 1)
            XCTAssertTrue(badRes.error.contains("损坏") || badRes.error.contains("格式无效"), badRes.error)
        }
    }

    func testClipboardPasteUsesTheSameSocketAndSessionToken() throws {
        try withSocketRoot { root in
            let path = root.appendingPathComponent("control.sock").path
            let listener = try bindSocket(path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 2), 0)
            let attach = try ControlConnection(path: path)
            let account = try XCTUnwrap(AccountID("example"))
            let token = UUID().uuidString
            let served = XCTestExpectation(description: "paste side request received")
            DispatchQueue.global().async {
                defer { served.fulfill() }
                let attachPeer = accept(listener, nil, nil)
                guard attachPeer >= 0 else { return XCTFail("Could not accept attach") }
                defer { close(attachPeer) }
                var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&ready, 1, 2_000) == 1 else { return XCTFail("No paste side connection") }
                let pastePeer = accept(listener, nil, nil)
                guard pastePeer >= 0 else { return XCTFail("Could not accept paste") }
                defer { close(pastePeer) }
                var line = Data()
                while let byte = IO.read(pastePeer, max: 1), byte != Data([10]) { line.append(byte) }
                XCTAssertEqual(try? ControlRequest.parse(line).get(), .pasteClipboardImage(account, pasteToken: token))
                XCTAssertTrue(IO.writeAll(pastePeer, ControlResponse.ok(["disposition": "ready", "notice": "已将剪贴板图片粘贴到「Example」"])))
            }
            XCTAssertEqual(attach.clipboardPasteHandler(account: account, token: token)(), .ready(notice: "已将剪贴板图片粘贴到「Example」"))
            wait(for: [served], timeout: 3)
            XCTAssertEqual(ControlResponse.parse(ControlResponse.ok(["paste_token": token]))?.pasteToken, token)
            XCTAssertThrowsError(try ControlRequest.parse(ControlRequest.pasteClipboardImage(account, pasteToken: "invalid").line()).get())
        }
    }

    func testAttachForwardsCreditLimitedInputAndOneExplicitEOF() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 1), 0)

            let process = Process()
            process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cch")
            process.arguments = ["fixture", "--", "cat"]
            process.currentDirectoryURL = root
            process.environment = ["CCHOUSE_HOME": root.path, "CCH_EXPECT_APP_PID": String(getpid())]
            let pipe = Pipe()
            process.standardInput = pipe
            let stdout = Pipe(), stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            let input = Data("last line without newline".utf8)
            try pipe.fileHandleForWriting.write(contentsOf: input)
            try pipe.fileHandleForWriting.close()
            let exited = XCTestExpectation(description: "cch exits after receiving the guest exit frame")
            process.terminationHandler = { _ in exited.fulfill() }
            try process.run()
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }

            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 5_000) == 1, (ready.revents & Int16(POLLIN)) != 0 else {
                return XCTFail("cch did not connect to the test control socket")
            }
            let peer = accept(listener, nil, nil)
            guard peer >= 0 else { return XCTFail("accept failed") }
            defer { close(peer) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            var one: Int32 = 1
            XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)), 0)
            XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)), 0)

            var request = Data()
            while let byte = IO.read(peer, max: 1), byte != Data([0x0A]) { request.append(byte) }
            guard case .attachV2(let account, let session) = try ControlRequest.parse(request).get() else {
                return XCTFail("Expected attach_v2 request")
            }
            XCTAssertEqual(account.rawValue, "fixture")
            XCTAssertEqual(session.exec, ["cat"])
            XCTAssertFalse(session.tty)
            XCTAssertEqual(session.stdin, .pipe)
            let caps = AttachV2.baseCaps + ["share_fence"]
            XCTAssertTrue(IO.writeAll(peer, ControlResponse.ok(["mode": "pipe", "caps": caps, "cgroup_reap": false,
                                                                "notice": "interactive-only notice"])
                                      + PTYFrame(.window, Data(#"{"bytes":2}"#.utf8)).encoded()))

            var decoder = PTYFrameDecoder()
            var received = Data()
            var ended = false
            while !ended, let chunk = IO.read(peer) {
                for frame in try decoder.feed(chunk) {
                    if received.isEmpty {
                        XCTAssertEqual(frame.kind, .data)
                        XCTAssertEqual(frame.payload.count, 2)
                        var noCredit = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                        XCTAssertEqual(poll(&noCredit, 1, 50), 0)
                        XCTAssertTrue(IO.writeAll(peer, PTYFrame(.window, Data(#"{"bytes":262142}"#.utf8)).encoded()))
                    }
                    if frame.kind == .stdinEOF {
                        XCTAssertTrue(frame.payload.isEmpty)
                        XCTAssertFalse(ended)
                        ended = true
                    } else {
                        XCTAssertEqual(frame.kind, .data)
                        received.append(frame.payload)
                    }
                }
            }
            XCTAssertTrue(ended)
            XCTAssertEqual(received, input)
            let output = Data(#"{"result":"ok"}"#.utf8) + Data([10])
            let diagnostic = Data("guest stderr\n".utf8)
            XCTAssertTrue(IO.writeAll(peer, PTYFrame(.data, output).encoded()
                                      + PTYFrame(.stderr, diagnostic).encoded()
                                      + PTYFrame(.exit, Data("{\"code\":7}".utf8)).encoded()))
            wait(for: [exited], timeout: 5)
            if !process.isRunning {
                XCTAssertEqual(process.terminationStatus, 7)
                XCTAssertEqual(stdout.fileHandleForReading.readDataToEndOfFile(), output)
                XCTAssertEqual(stderr.fileHandleForReading.readDataToEndOfFile(), diagnostic)
            }
        }
    }

    func testSharePromptRetriesWithOnlyTheAdvertisedReadOnlyLimit() throws {
        for (readOnly, warn, answer) in [(true, false, "y"), (true, false, "n"), (false, false, "y"),
                                         (false, true, "y"), (false, true, "n")] {
            try withSocketRoot { root in
                let paths = CCHPaths(root: root)
                try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
                let listener = try bindSocket(paths.controlSocket.path)
                defer { close(listener) }
                XCTAssertEqual(listen(listener, 2), 0)
                var master: Int32 = -1, slave: Int32 = -1
                guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.ENOTTY) }
                defer { close(master); close(slave) }
                let p = process(root, ["-t", "attach", "chosen", "--", "pwd"])
                let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
                p.standardInput = terminal
                p.standardOutput = terminal
                p.standardError = terminal
                let ended = observe(p)
                try p.run()
                defer { killIfRunning(p) }
                let peer = try acceptPeer(listener)
                defer { close(peer) }
                guard case .attachV2(_, let session) = try receiveRequest(peer) else { return XCTFail() }
                XCTAssertEqual(session.share, .ask)
                var fields: [String: Any] = ["folder_path": "/repo", "share_token": "1:2"]
                if readOnly { fields["share_read_only"] = true }
                if warn { fields["share_interrupt_warning"] = true }
                XCTAssertTrue(IO.writeAll(peer, ControlResponse.error("unshared", code: "folder_unshared", extra: fields)))
                let access = readOnly ? "只能读取，不能修改" : "可以读写"
                let warning = warn ? "其他终端里正在跑的命令可能会读写文件失败。请先保存文件，或等命令跑完再共享。\r\n" : ""
                let prompt = "当前目录 /repo 还没有共享给 chosen。共享后环境\(access)这个文件夹（之后不再询问）。\r\n\(warning)共享并在这里运行？[Y/n] "
                XCTAssertEqual(try readExactly(master, prompt.utf8.count), Data(prompt.utf8))
                XCTAssertTrue(IO.writeAll(master, Data((answer + "\n").utf8)))
                let retry = try acceptPeer(listener)
                defer { close(retry) }
                guard case .attachV2(_, let confirmed) = try receiveRequest(retry) else { return XCTFail() }
                let allow = AttachShare.allow(FolderIdentity(dev: 1, ino: 2), readOnly: readOnly)
                XCTAssertEqual(confirmed.share, answer == "y" ? allow : .skip)
                XCTAssertEqual(confirmed.cwd, session.cwd)
                XCTAssertEqual(confirmed.exec, ["pwd"])
                XCTAssertTrue(IO.writeAll(retry, ControlResponse.error("done", code: "folder_changed")))
                wait(for: [ended], timeout: 3)
            }
        }
    }

    func testOldAppAndUnsharedNonInteractiveFailWithoutRetryOrStateWrite() throws {
        for (error, expected) in [(ControlResponse.error("unknown cmd attach_v2", code: "bad_request"), 125),
                                  (ControlResponse.error("unshared", code: "folder_unshared",
                                    extra: ["folder_path": "/repo", "share_token": "1:2"]), 3),
                                  (ControlResponse.error("unshared", code: "folder_unshared",
                                    extra: ["folder_path": "/repo", "share_token": "1:2", "share_read_only": true]), 3)] {
            try withSocketRoot { root in
                let paths = CCHPaths(root: root)
                try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
                let state = Data(#"{"default_account":"another"}"#.utf8)
                try state.write(to: paths.stateFile)
                let listener = try bindSocket(paths.controlSocket.path)
                defer { close(listener) }
                XCTAssertEqual(listen(listener, 2), 0)
                let p = process(root, ["claude", "-p", "hi"], environment: ["CCH_ACCOUNT": "chosen", "LANG": "C"])
                let ended = observe(p)
                try p.run()
                defer { killIfRunning(p) }
                let peer = try acceptPeer(listener)
                defer { close(peer) }
                guard case .attachV2(let account, let session) = try receiveRequest(peer) else {
                    return XCTFail("Expected direct attach to the chosen account")
                }
                XCTAssertEqual(account.rawValue, "chosen")
                XCTAssertEqual(session.exec, ["claude", "-p", "hi"])
                XCTAssertEqual(session.env, ["LANG": "C"])
                XCTAssertTrue(IO.writeAll(peer, error))
                wait(for: [ended], timeout: 3)
                if !p.isRunning { XCTAssertEqual(p.terminationStatus, Int32(expected)) }
                var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                XCTAssertEqual(poll(&ready, 1, 25), 0)
                XCTAssertEqual(try Data(contentsOf: paths.stateFile), state)
            }
        }
    }

    func testVersionWithoutAppVerifiesCacheAndInvokesAlias() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            let version = "2.1.334"
            let dir = paths.claudeVersionsDir.appendingPathComponent(version)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
            let binary = dir.appendingPathComponent("claude")
            let receipt = dir.appendingPathComponent("manifest.json")
            let payload = Data([0, 1, 2])
            let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            try payload.write(to: binary)
            try JSONEncoder().encode(ClaudeCacheReceipt(checksum: checksum, size: 3)).write(to: receipt)
            let alias = root.appendingPathComponent("cch-claude")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: executable)
            for step in 0...2 {
                if step == 1 { try Data([0, 1, 3]).write(to: binary) }
                if step == 2 {
                    try payload.write(to: binary)
                    try FileManager.default.removeItem(at: receipt)
                }
                let args = [["--version"], ["claude", "--version"], ["-v"]][step]
                let p = process(root, args)
                if step != 1 { p.executableURL = alias }
                let out = Pipe()
                p.standardOutput = out
                let ended = observe(p)
                try p.run()
                defer { killIfRunning(p) }
                wait(for: [ended], timeout: 3)
                if !p.isRunning {
                    XCTAssertEqual(p.terminationStatus, step == 0 ? 0 : 125)
                    XCTAssertEqual(out.fileHandleForReading.readDataToEndOfFile(),
                                   step == 0 ? Data("\(version) (Claude Code)\n".utf8) : Data())
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.stateFile.path))
        }
    }

    func testVersionProbeExecutesOnlyForRunningChosenAccount() throws {
        for accountExists in [true, false] {
            try withSocketRoot { root in
                let paths = CCHPaths(root: root)
                try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
                let listener = try bindSocket(paths.controlSocket.path)
                defer { close(listener) }
                XCTAssertEqual(listen(listener, 2), 0)
                let p = process(root, ["claude", "--version"], environment: ["CCH_ACCOUNT": "chosen"])
                let output = Pipe()
                p.standardOutput = output
                let ended = observe(p)
                try p.run()
                defer { killIfRunning(p) }
                let query = try acceptPeer(listener)
                XCTAssertEqual(try receiveRequest(query), .list)
                let accounts = accountExists ? [AccountSummary(id: "chosen", displayName: "fixture", state: .pausedDisconnected)] : []
                XCTAssertTrue(IO.writeAll(query, ControlResponse.list(accounts)))
                close(query)
                let guestVersion = Data("99.1.2 (Claude Code)\n".utf8)
                if accountExists {
                    let peer = try acceptPeer(listener)
                    defer { close(peer) }
                    guard case .attachV2(let id, let session) = try receiveRequest(peer) else { return XCTFail("Missing version attach") }
                    XCTAssertEqual(id.rawValue, "chosen")
                    XCTAssertEqual(session.cwd, .guestHome)
                    XCTAssertEqual(session.stdin, .null)
                    XCTAssertTrue(session.isVersionProbe)
                    XCTAssertNil(session.env["CCH_ACCOUNT"])
                    XCTAssertTrue(IO.writeAll(peer, response(tty: false) + PTYFrame.data(guestVersion).encoded()
                                              + PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
                }
                wait(for: [ended], timeout: 3)
                if !p.isRunning {
                    XCTAssertEqual(p.terminationStatus, accountExists ? 0 : 125)
                    XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(), accountExists ? guestVersion : Data())
                }
            }
        }
    }

    /// HR-1: `--version` falls back to `cachedVersion()` when the server replies `not_running` or `busy`.
    func testVersionProbeFallsBackToCachedVersionOnBusyAndNotRunning() throws {
        for code in ["not_running", "busy"] {
            try withSocketRoot { root in
                let paths = CCHPaths(root: root)
                let version = "2.1.439"
                let dir = paths.claudeVersionsDir.appendingPathComponent(version)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
                let binary = dir.appendingPathComponent("claude")
                let receipt = dir.appendingPathComponent("manifest.json")
                let payload = Data([9, 8, 7])
                let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                try payload.write(to: binary)
                try JSONEncoder().encode(ClaudeCacheReceipt(checksum: checksum, size: 3)).write(to: receipt)

                try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
                let listener = try bindSocket(paths.controlSocket.path)
                defer { close(listener) }
                XCTAssertEqual(listen(listener, 2), 0)

                let p = process(root, ["claude", "--version"], environment: ["CCH_ACCOUNT": "chosen"])
                let output = Pipe()
                p.standardOutput = output
                let ended = observe(p)
                try p.run()
                defer { killIfRunning(p) }

                let query = try acceptPeer(listener)
                XCTAssertEqual(try receiveRequest(query), .list)
                let accounts = [AccountSummary(id: "chosen", displayName: "fixture", state: .pausedDisconnected)]
                XCTAssertTrue(IO.writeAll(query, ControlResponse.list(accounts)))
                close(query)

                let peer = try acceptPeer(listener)
                defer { close(peer) }
                guard case .attachV2(_, let session) = try receiveRequest(peer) else {
                    return XCTFail("Missing version attach")
                }
                XCTAssertTrue(session.isVersionProbe)
                XCTAssertTrue(IO.writeAll(peer, ControlResponse.error("账号环境正忙", code: code)))

                wait(for: [ended], timeout: 3)
                if !p.isRunning {
                    XCTAssertEqual(p.terminationStatus, 0, "Expected cachedVersion fallback for code=\(code)")
                    XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(),
                                   Data("\(version) (Claude Code)\n".utf8), "code=\(code)")
                }
            }
        }
    }

    func testPtyCtrlCIsDataAndSignalsInterruptAnEmptyWindow() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 2), 0)
            var master: Int32 = -1, slave: Int32 = -1
            guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.ENOTTY) }
            defer { close(master); close(slave) }
            var before = termios(), after = termios()
            XCTAssertEqual(tcgetattr(slave, &before), 0)
            let flags = fcntl(slave, F_GETFL) & O_NONBLOCK
            let p = process(root, ["-t", "--guest-cwd", "/work", "attach", "chosen", "--", "cat"])
            let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
            p.standardInput = terminal
            p.standardOutput = terminal
            p.standardError = terminal
            let ended = observe(p)
            try p.run()
            defer { killIfRunning(p) }
            let peer = try acceptPeer(listener)
            defer { close(peer) }
            guard case .attachV2(_, let session) = try receiveRequest(peer) else { return XCTFail("Missing PTY request") }
            XCTAssertTrue(session.tty)
            let modes = Data("\u{1b}[?1049h\u{1b}[>5u\u{1b}[>4;2m".utf8)
            let accepted = ControlResponse.ok(["mode": "pty", "caps": AttachV2.baseCaps, "cgroup_reap": false,
                                               "notice": "已在环境家目录运行"])
            XCTAssertTrue(IO.writeAll(peer, accepted + PTYFrame(.window, Data(#"{"bytes":1}"#.utf8)).encoded()
                                      + PTYFrame.data(modes).encoded()))
            let notice = Data("cch: 已在环境家目录运行\r\n".utf8)
            XCTAssertEqual(try readExactly(master, notice.count), notice)
            let ptyOutput = try readExactly(master, modes.count)
            XCTAssertEqual(ptyOutput, modes)
            XCTAssertTrue(IO.writeAll(master, Data([3, 120])))
            let key = try readFrame(peer)
            XCTAssertEqual(key, .data(Data([3])))
            XCTAssertEqual(kill(p.processIdentifier, SIGINT), 0)
            let signalFrame = try readFrame(peer)
            XCTAssertEqual(signalFrame, PTYFrame.Signal.interrupt.frame())
            XCTAssertTrue(p.isRunning)
            XCTAssertEqual(kill(p.processIdentifier, SIGINT), 0)
            wait(for: [ended], timeout: 3)
            if !p.isRunning { XCTAssertEqual(p.terminationStatus, 125) }
            XCTAssertEqual(fcntl(slave, F_GETFL) & O_NONBLOCK, flags)
            XCTAssertEqual(tcgetattr(slave, &after), 0)
            XCTAssertEqual(before.c_lflag & ~tcflag_t(PENDIN), after.c_lflag & ~tcflag_t(PENDIN))
            let reset = Data("\u{1b}[?1049l\u{1b}[<1u\u{1b}[>4;0m\u{1b}[0m\u{1b}[?25h".utf8)
            XCTAssertEqual(try readExactly(master, reset.count), reset)
        }
    }

    func testTerminationGraceEndsUnresponsiveSession() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 2), 0)
            let p = process(root, ["--guest-cwd", "/work", "attach", "chosen", "--", "cat"])
            let ended = observe(p)
            try p.run()
            defer { killIfRunning(p) }
            let peer = try acceptPeer(listener)
            defer { close(peer) }
            _ = try receiveRequest(peer)
            XCTAssertTrue(IO.writeAll(peer, response(tty: false)))
            XCTAssertEqual(try readFrame(peer).kind, .stdinEOF)
            XCTAssertEqual(kill(p.processIdentifier, SIGTERM), 0)
            XCTAssertEqual(try readFrame(peer), PTYFrame.Signal.terminate.frame())
            XCTAssertTrue(p.isRunning)
            wait(for: [ended], timeout: 12)
            if !p.isRunning { XCTAssertEqual(p.terminationStatus, 125) }
        }
    }

    func testHundredMiBStdinStaysWithinCreditAndFrameBounds() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 2), 0)
            let bytes = 100 * 1024 * 1024
            let inputPath = root.appendingPathComponent("input").path
            let fd = open(inputPath, O_RDWR | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            XCTAssertEqual(ftruncate(fd, off_t(bytes)), 0)
            let p = process(root, ["--guest-cwd", "/work", "attach", "chosen", "--", "cat"])
            p.standardInput = input
            let ended = observe(p)
            try p.run()
            defer { killIfRunning(p) }
            let peer = try acceptPeer(listener)
            defer { close(peer) }
            _ = try receiveRequest(peer)
            let totalCredit = PTYFrame.maxInputCredit
            func window(_ credit: Int) -> Data { PTYFrame(.window, Data("{\"bytes\":\(credit)}".utf8)).encoded() }
            XCTAssertTrue(IO.writeAll(peer, response(tty: false) + window(totalCredit)))
            var received = 0, credit = totalCredit
            while true {
                let frame = try readFrame(peer)
                if frame.kind == .stdinEOF { break }
                guard frame.kind == .data, !frame.payload.isEmpty, frame.payload.count <= min(credit, PTYFrame.maxInputFrame) else {
                    return XCTFail("Guest received DATA outside the granted window")
                }
                received += frame.payload.count
                credit -= frame.payload.count
                if credit <= totalCredit / 2 && received < bytes {
                    XCTAssertTrue(IO.writeAll(peer, window(totalCredit - credit)))
                    credit = totalCredit
                }
            }
            XCTAssertEqual(received, bytes)
            XCTAssertTrue(IO.writeAll(peer, PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
            wait(for: [ended], timeout: 3)
            if !p.isRunning { XCTAssertEqual(p.terminationStatus, 0) }
        }
    }

    func testPipeModeDoesNotReadTerminalStdinWithAutomaticOrForcedMode() throws {
        for forcePipe in [false, true] {
            try withSocketRoot { root in
                let paths = CCHPaths(root: root)
                try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
                let listener = try bindSocket(paths.controlSocket.path)
                defer { close(listener) }
                XCTAssertEqual(listen(listener, 2), 0)
                var master: Int32 = -1, slave: Int32 = -1
                guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.ENOTTY) }
                defer { close(master); close(slave) }
                let p = process(root, (forcePipe ? ["-T"] : []) + ["--guest-cwd", "/work", "claude", "-p", "hi"],
                                environment: ["CCH_ACCOUNT": "chosen"])
                let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
                p.standardInput = terminal
                if forcePipe { p.standardOutput = terminal }
                let ended = observe(p)
                try p.run()
                defer { killIfRunning(p) }
                let peer = try acceptPeer(listener)
                defer { close(peer) }
                guard case .attachV2(_, let session) = try receiveRequest(peer) else { return XCTFail("Missing pipe request") }
                XCTAssertFalse(session.tty)
                XCTAssertEqual(session.stdin, .null)
                XCTAssertTrue(IO.writeAll(peer, response(tty: false)
                                          + PTYFrame(.window, Data(#"{"bytes":262144}"#.utf8)).encoded()))
                XCTAssertTrue(IO.writeAll(master, Data("not sent\n".utf8)))
                var socketRead = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
                XCTAssertEqual(poll(&socketRead, 1, 50), 0)
                XCTAssertTrue(IO.writeAll(peer, PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
                wait(for: [ended], timeout: 3)
                if !p.isRunning { XCTAssertEqual(p.terminationStatus, 0) }
            }
        }
    }

    func testPipeModeSuppressesNoticeEvenWithTerminalStderr() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 1), 0)
            var master: Int32 = -1, slave: Int32 = -1
            guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw POSIXError(.ENOTTY) }
            defer { close(master); close(slave) }
            let p = process(root, ["-T", "--guest-cwd", "/work", "claude", "-p", "hi"])
            p.standardError = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
            let ended = observe(p)
            try p.run()
            defer { killIfRunning(p) }
            let query = try acceptPeer(listener)
            defer { close(query) }
            XCTAssertEqual(try receiveRequest(query), .getDefault)
            XCTAssertTrue(IO.writeAll(query, ControlResponse.ok(["account": "chosen"])))
            let peer = try acceptPeer(listener)
            defer { close(peer) }
            guard case .attachV2(let account, let session) = try receiveRequest(peer) else { return XCTFail("Missing pipe request") }
            XCTAssertEqual(account.rawValue, "chosen")
            XCTAssertEqual(session.exec, ["claude", "-p", "hi"])
            XCTAssertFalse(session.tty)
            let accepted = ControlResponse.ok(["mode": "pipe", "caps": AttachV2.baseCaps, "cgroup_reap": false,
                                               "notice": "interactive-only notice"])
            XCTAssertTrue(IO.writeAll(peer, accepted + PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
            wait(for: [ended], timeout: 3)
            if !p.isRunning { XCTAssertEqual(p.terminationStatus, 0) }
            var pending = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            XCTAssertEqual(poll(&pending, 1, 0), 0, "Pipe session wrote a notice to terminal stderr")
        }
    }

    func testClosedDownstreamFailsEvenAfterExitZero() throws {
        try withSocketRoot { root in
            let paths = CCHPaths(root: root)
            try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: false)
            let listener = try bindSocket(paths.controlSocket.path)
            defer { close(listener) }
            XCTAssertEqual(listen(listener, 2), 0)
            let p = process(root, ["--guest-cwd", "/work", "attach", "chosen", "--", "cat"])
            let out = Pipe()
            p.standardOutput = out
            let ended = observe(p)
            try p.run()
            defer { killIfRunning(p) }
            try out.fileHandleForReading.close()
            let peer = try acceptPeer(listener)
            defer { close(peer) }
            _ = try receiveRequest(peer)
            XCTAssertTrue(IO.writeAll(peer, response(tty: false) + PTYFrame.data(Data("tail".utf8)).encoded()
                                      + PTYFrame(.exit, Data(#"{"code":0}"#.utf8)).encoded()))
            wait(for: [ended], timeout: 3)
            if !p.isRunning { XCTAssertEqual(p.terminationStatus, 125) }
        }
    }

    private func runPlugin(_ root: URL, _ args: [String], environment: [String: String] = [:],
                           request: ControlRequest, reply: Data?) throws -> (status: Int32, output: String, error: String) {
        let paths = CCHPaths(root: root)
        try FileManager.default.createDirectory(at: paths.runDir, withIntermediateDirectories: true)
        let listener = try bindSocket(paths.controlSocket.path)
        defer { close(listener); unlink(paths.controlSocket.path) }
        XCTAssertEqual(listen(listener, 2), 0)
        let result = try capture(process(root, args, environment: environment)) {
            let peer = try acceptPeer(listener)
            defer { close(peer) }
            XCTAssertEqual(try receiveRequest(peer), request)
            if let reply { XCTAssertTrue(IO.writeAll(peer, reply)) }
        }
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&ready, 1, 0), 0, "Extension command opened a second connection")
        return result
    }

    private func capture(_ process: Process, exchange: () throws -> Void = {}) throws
        -> (status: Int32, output: String, error: String) {
        let output = Pipe(), error = Pipe()
        process.standardOutput = output
        process.standardError = error
        let ended = observe(process)
        try process.run()
        defer { killIfRunning(process) }
        let exchanged = Result { try exchange() }
        wait(for: [ended], timeout: 3)
        try exchanged.get()
        guard !process.isRunning else { throw POSIXError(.ETIMEDOUT) }
        return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private var executable: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("cch")
    }

    private func process(_ root: URL, _ args: [String], environment: [String: String] = [:]) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        process.currentDirectoryURL = root
        process.environment = ["CCHOUSE_HOME": root.path, "CCH_EXPECT_APP_PID": String(getpid())]
            .merging(environment) { _, rhs in rhs }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func observe(_ process: Process) -> XCTestExpectation {
        let ended = expectation(description: "CLI process exited")
        process.terminationHandler = { _ in ended.fulfill() }
        return ended
    }

    private func killIfRunning(_ process: Process) {
        if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
    }

    private func acceptPeer(_ listener: Int32) throws -> Int32 {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 3000) > 0 else { throw POSIXError(.ETIMEDOUT) }
        let peer = accept(listener, nil, nil)
        guard peer >= 0 else { throw POSIXError(.EIO) }
        _ = fcntl(peer, F_SETNOSIGPIPE, 1)
        return peer
    }

    private func receiveRequest(_ peer: Int32) throws -> ControlRequest {
        var line = Data()
        while line.count < 64 * 1024 {
            let byte = try readExactly(peer, 1)
            if byte == Data([10]) { return try ControlRequest.parse(line).get() }
            line.append(byte)
        }
        throw POSIXError(.EMSGSIZE)
    }

    private func readFrame(_ fd: Int32) throws -> PTYFrame {
        let header = try readExactly(fd, 5)
        let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard let raw = header.first, let kind = PTYFrame.Kind(rawValue: raw), length <= 64 * 1024 else {
            throw FrameError.invalidPayload
        }
        return PTYFrame(kind, try readExactly(fd, length))
    }

    private func readExactly(_ fd: Int32, _ size: Int) throws -> Data {
        var data = Data()
        while data.count < size {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 2000) > 0, let chunk = IO.read(fd, max: size - data.count) else {
                throw POSIXError(.ETIMEDOUT)
            }
            data.append(chunk)
        }
        return data
    }

    private func response(tty: Bool) -> Data {
        ControlResponse.ok(["mode": tty ? "pty" : "pipe", "caps": AttachV2.baseCaps, "cgroup_reap": false])
    }

    private func withSocketRoot(_ test: (URL) throws -> Void) throws {
        // Keep the entire fixture path under sockaddr_un.sun_path's limit on macOS.
        let root = URL(fileURLWithPath: "/tmp/cch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root)
    }

    private func bindSocket(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(error)
        }
        return fd
    }
}
