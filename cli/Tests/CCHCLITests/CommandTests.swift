import CCHCLI
import CCHCore
import Darwin
import XCTest

final class CommandTests: XCTestCase {
    func testInvocationPreservesAliasAndClaudeArguments() throws {
        let env = ["CCH_ACCOUNT": "chosen", "CCH_TTY": "0", "CLAUDE_CODE_ENTRYPOINT": "sdk", "DISALLOWED": "marker",
                   "MAX_THIN\u{212A}ING_TOKENS": "non-ASCII key"]
        let alias = try Command.Invocation(argv: ["/bin/cch-claude", "-t", "--", "-T"], environment: env,
                                           stdinIsTTY: true, stdoutIsTTY: true)
        let session = try XCTUnwrap(alias.session(cols: 80, rows: 24, hostCwd: "/repo"))
        XCTAssertEqual(alias.command, .claude(["-t", "--", "-T"]))
        XCTAssertEqual(alias.accountOverride, AccountID("chosen"))
        XCTAssertEqual(session.exec, ["claude", "-t", "--", "-T"])
        XCTAssertFalse(session.tty)
        XCTAssertEqual(session.stdin, .null)
        XCTAssertEqual(Set(session.env.keys), ["CLAUDE_CODE_ENTRYPOINT"])
        XCTAssertTrue(session.env["CLAUDE_CODE_ENTRYPOINT"] == "sdk")
        let forced = try Command.Invocation(argv: ["cch", "-t", "claude", "-T"], environment: env,
                                             stdinIsTTY: true, stdoutIsTTY: false)
        XCTAssertTrue(forced.session(cols: 80, rows: 24, hostCwd: "/repo")?.tty == true)
        XCTAssertEqual(forced.command, .claude(["-T"]))
    }

    /// The guest has only the C locales: anything else would make bash warn on every start.
    func testMacLocaleBecomesOneTheGuestHas() throws {
        for (mac, guest) in [
            (["LANG": "zh_CN.UTF-8", "LC_ALL": "zh_CN.UTF-8"], ["LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"]),
            (["LANG": "en_US.UTF-8", "LC_CTYPE": "UTF-8"], ["LANG": "C.UTF-8", "LC_CTYPE": "C.UTF-8"]),
            (["LANG": "C", "LC_CTYPE": "UTF-8"], ["LANG": "C", "LC_CTYPE": "C.UTF-8"]),
            (["LANG": "C", "LC_ALL": "zh_CN.UTF-8"], ["LANG": "C", "LC_ALL": "C.UTF-8"]),
            (["LANG": "C.UTF-8", "LC_ALL": "POSIX", "LC_CTYPE": ""], ["LANG": "C.UTF-8", "LC_ALL": "POSIX", "LC_CTYPE": ""]),
            (["COLORTERM": "truecolor"], ["COLORTERM": "truecolor"]),
        ] {
            for argv in [["cch", "fixture"], ["cch", "claude"]] {
                let invocation = try Command.Invocation(argv: argv, environment: mac, stdinIsTTY: true, stdoutIsTTY: true)
                XCTAssertEqual(invocation.session(cols: 80, rows: 24, hostCwd: "/repo")?.env, guest)
            }
        }
    }

    func testPipeDefaultsAndTopLevelOptions() throws {
        func session(_ args: [String], stdin: Bool, stdout: Bool) throws -> AttachV2 {
            let invocation = try Command.Invocation(argv: ["cch"] + args, environment: [:], stdinIsTTY: stdin, stdoutIsTTY: stdout)
            return try XCTUnwrap(invocation.session(cols: 80, rows: 24, hostCwd: "/repo"))
        }
        XCTAssertEqual(try session(["claude", "-p", "hi"], stdin: true, stdout: false).stdin, .null)
        XCTAssertEqual(try session(["-T", "claude", "-p", "hi"], stdin: true, stdout: true).stdin, .null)
        XCTAssertEqual(try session(["claude", "-p", "hi"], stdin: false, stdout: true).stdin, .pipe)
        XCTAssertTrue(try session(["fixture"], stdin: false, stdout: false).tty)
        XCTAssertThrowsError(try session(["-T", "fixture"], stdin: true, stdout: true))
        let options = try session(["-T", "--stdin=pipe", "--guest-cwd", "/work", "--require-cgroup-reap", "attach",
                                   "fixture", "--", "cat", "-t"], stdin: true, stdout: true)
        XCTAssertEqual(options.stdin, .pipe)
        XCTAssertEqual(options.cwd, .guestPath("/work"))
        XCTAssertEqual(options.exec, ["cat", "-t"])
        XCTAssertEqual(options.requiredCaps, [AttachV2.requireCgroupReap])
    }

    func testInvalidHostEnvironmentFailsWithoutEcho() {
        for env in [["CCH_TTY": "sensitive-marker"], ["CCH_ACCOUNT": "sensitive-marker/invalid"]] {
            XCTAssertThrowsError(try Command.Invocation(argv: ["cch", "claude"], environment: env,
                                                        stdinIsTTY: true, stdoutIsTTY: true)) {
                XCTAssertFalse(String(describing: $0).contains("sensitive-marker"))
            }
        }
    }
    func id(_ s: String) -> AccountID { AccountID(s)! }

    func testParse() {
        XCTAssertEqual(try Command.parse([]).get(), .help)
        XCTAssertEqual(try Command.parse(["list"]).get(), .list)
        XCTAssertEqual(try Command.parse(["start", "cc01"]).get(), .start(id("cc01")))
        XCTAssertEqual(try Command.parse(["stop", "cc01"]).get(), .stop(id("cc01")))
        XCTAssertEqual(try Command.parse(["ssh-proxy", "work"]).get(), .sshProxy(id("work")))
        XCTAssertEqual(try Command.parse(["cc01"]).get(), .attach(id("cc01"), exec: []))
        XCTAssertEqual(try Command.parse(["cc01", "--", "claude", "-c"]).get(), .attach(id("cc01"), exec: ["claude", "-c"]))
        XCTAssertEqual(try Command.parse(["attach", "list"]).get(), .attach(id("list"), exec: []))
    }

    func testParseErrors() {
        XCTAssertEqual(Command.parse(["start"]), .failure(.missingAccount("start")))
        XCTAssertEqual(Command.parse(["Bad_Name"]), .failure(.badAccount("Bad_Name")))
        XCTAssertEqual(Command.parse(["cc01", "claude"]), .failure(.unexpected("claude")))
        XCTAssertEqual(Command.parse(["stop", "a", "b"]), .failure(.unexpected("b")))
        XCTAssertEqual(Command.parse(["list", "x"]), .failure(.unexpected("x")))
    }

    func testPluginSubcommandRoutingAndExplicitAttachFallback() throws {
        for name in ["plugin", "p"] {
            XCTAssertEqual(try Command.parse([name]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "-h"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "--help"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "help"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "help", "on"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "ls", "--help"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "on", "--help"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse([name, "add", "-h"]).get(), .plugin(.help))
            XCTAssertEqual(try Command.parse(["attach", name]).get(), .attach(id(name), exec: []))
            XCTAssertEqual(try Command.parse(["attach", name, "--", "ls", "-a"]).get(),
                           .attach(id(name), exec: ["ls", "-a"]))
            XCTAssertEqual(try Command.parse(["attach", name, "--", "on"]).get(),
                           .attach(id(name), exec: ["on"]))
            if case .failure(.invalidOption(let message)) = Command.parse([name, "unknown"]) {
                XCTAssertTrue(message.contains("未知的扩展子命令"), message)
                XCTAssertTrue(message.contains("unknown"), message)
            } else {
                XCTFail("Expected unknown plugin subcommand error for \(name) unknown")
            }
            if case .failure(.invalidOption(let message)) = Command.parse([name, "--unknown"]) {
                XCTAssertTrue(message.contains("未知选项"), message)
            } else {
                XCTFail("Expected unknown option error for \(name) --unknown")
            }
        }
    }

    func testVersionUnknownOptionsSubcommandHelpAndCCHTTYScope() throws {
        XCTAssertEqual(try Command.parse(["--version"]).get(), .version)
        XCTAssertEqual(try Command.parse(["-v"]).get(), .version)
        XCTAssertNil(Command.version.request(cols: 80, rows: 24, cwd: nil))

        for unknown in [["--unknown"], ["-x"], ["start", "--foo"], ["list", "--foo"], ["use", "--foo"]] {
            if case .failure(.invalidOption(let message)) = Command.parse(unknown) {
                XCTAssertTrue(message.contains("未知选项"), "\(unknown): \(message)")
                XCTAssertFalse(message.contains("无效的环境"), "\(unknown): \(message)")
            } else {
                XCTFail("Expected unknown option error for \(unknown), got \(Command.parse(unknown))")
            }
        }

        for helpArgs in [["list", "--help"], ["list", "-h"], ["ls", "--help"], ["start", "--help"],
                         ["stop", "-h"], ["ssh-proxy", "--help"], ["attach", "--help"], ["use", "--help"],
                         ["help", "list"]] {
            XCTAssertEqual(try Command.parse(helpArgs).get(), .help, "\(helpArgs)")
        }
        XCTAssertEqual(try Command.parse(["help", "plugin"]).get(), .plugin(.help))
        XCTAssertEqual(try Command.parse(["help", "p"]).get(), .plugin(.help))
        // `claude` and `--` still pass `--help` straight through to the guest command.
        XCTAssertEqual(try Command.parse(["claude", "--help"]).get(), .claude(["--help"]))
        XCTAssertEqual(try Command.parse(["attach", "cc01", "--", "--help"]).get(), .attach(id("cc01"), exec: ["--help"]))
        XCTAssertEqual(try Command.parse(["cc01", "--", "--help"]).get(), .attach(id("cc01"), exec: ["--help"]))

        // Invalid CCH_TTY must not block non-session commands.
        for args in [["--help"], ["-h"], ["--version"], ["-v"], ["list"], ["use"], ["start", "cc01"],
                     ["stop", "cc01"], ["ssh-proxy", "cc01"], ["plugin"], ["plugin", "ls"]] {
            XCTAssertNoThrow(try Command.Invocation(argv: ["cch"] + args, environment: ["CCH_TTY": "bad"],
                                                    stdinIsTTY: false, stdoutIsTTY: false), "\(args)")
        }
        for sessionArgs in [["claude"], ["cc01"], ["attach", "cc01"]] {
            XCTAssertThrowsError(try Command.Invocation(argv: ["cch"] + sessionArgs, environment: ["CCH_TTY": "bad"],
                                                        stdinIsTTY: true, stdoutIsTTY: true), "\(sessionArgs)")
        }

        // Version resolution from an enclosing app bundle and standalone fallback.
        let bundleDir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-ver-\(UUID().uuidString)")
        let contents = bundleDir.appendingPathComponent("cchouse.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundleDir) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleShortVersionString</key><string>0.1.35</string>
            <key>CFBundleVersion</key><string>36</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: contents.appendingPathComponent("Info.plist"))
        let bundledExe = contents.appendingPathComponent("Resources/bin/cch").path
        XCTAssertEqual(CLIVersion.resolve(executablePath: bundledExe), "cch 0.1.35 (36)")
        XCTAssertTrue(CLIVersion.resolve(executablePath: "/usr/local/bin/cch").hasPrefix("cch "))
    }

    func testPluginAccountFlagAcceptedBeforeOrAfterExtensionID() throws {
        XCTAssertEqual(try Command.parse(["plugin", "on", "-a", "fixture", "hello-http"]).get(),
                       .plugin(.on("hello-http", accountFlag: "fixture")))
        XCTAssertEqual(try Command.parse(["plugin", "off", "-a", "fixture", "hello-http"]).get(),
                       .plugin(.off("hello-http", accountFlag: "fixture")))
        XCTAssertEqual(try Command.parse(["plugin", "use", "-a", "fixture", "hello-http"]).get(),
                       .plugin(.use("hello-http", accountFlag: "fixture", force: false)))
        XCTAssertEqual(try Command.parse(["plugin", "use", "--force", "-a", "fixture", "hello-http"]).get(),
                       .plugin(.use("hello-http", accountFlag: "fixture", force: true)))
        XCTAssertEqual(try Command.parse(["plugin", "use", "-a", "fixture", "--force", "hello-http"]).get(),
                       .plugin(.use("hello-http", accountFlag: "fixture", force: true)))
    }

    func testPluginUseForceAcceptsEitherOrderAroundTheAccount() throws {
        XCTAssertEqual(try Command.parse(["plugin", "use", "hello-http"]).get(),
                       .plugin(.use("hello-http", accountFlag: nil)))
        XCTAssertEqual(try Command.parse(["p", "use", "hello-http", "--force"]).get(),
                       .plugin(.use("hello-http", accountFlag: nil, force: true)))
        for args in [["use", "hello-http", "-a", "fixture", "--force"], ["use", "hello-http", "--force", "-a", "fixture"]] {
            XCTAssertEqual(try Command.parse(["plugin"] + args).get(),
                           .plugin(.use("hello-http", accountFlag: "fixture", force: true)), "\(args)")
        }
        XCTAssertEqual(Command.parse(["plugin", "use", "hello-http", "--force", "--force"]), .failure(.unexpected("--force")))
        XCTAssertEqual(Command.parse(["plugin", "on", "hello-http", "--force"]), .failure(.unexpected("--force")))
        XCTAssertEqual(Command.parse(["plugin", "use", "hello-http", "--force", "-a"]),
                       .failure(.missingAccount("plugin use -a")))
        XCTAssertEqual(try PluginCommand.use("hello-http", accountFlag: "fixture", force: true)
            .request(cwd: "/", envAccount: nil),
                       .pluginUse("hello-http", .init(accountFlag: "fixture"), replaceLoopback: "*"))
        XCTAssertEqual(try PluginCommand.use("hello-http", accountFlag: nil).request(cwd: "/", envAccount: nil),
                       .pluginUse("hello-http", .init()))
        XCTAssertTrue(Command.usage.contains("cch plugin use <扩展> [-a <环境 ID>] [--force]"))
        XCTAssertFalse(Command.usage.contains("宿主"))
        XCTAssertFalse(Command.usage.contains("--require-cgroup-reap"))
        XCTAssertTrue(Command.usage.contains("共享并在这里运行？[Y/n]"))
        // `cch p` alone shows help. Only `ls` lists the extensions.
        XCTAssertEqual(try? Command.parse(["p"]).get(), .plugin(.help))
        XCTAssertEqual(try? Command.parse(["plugin"]).get(), .plugin(.help))
        XCTAssertEqual(try? Command.parse(["p", "ls"]).get(), .plugin(.list))
        XCTAssertEqual(try? Command.parse(["plugin", "ls"]).get(), .plugin(.list))
        for usage in [Command.usage, PluginCommand.usage] {
            XCTAssertTrue(usage.contains("（也可用 cch p ls）"), usage)
            XCTAssertFalse(usage.contains("别名 cch p"), usage)
        }
        XCTAssertFalse(PluginCommand.usage.contains("宿主"))
        XCTAssertTrue(Command.ParseError.missingAccount("use").description.contains("环境 ID"))
        XCTAssertTrue(Command.ParseError.missingAccount("use").description.contains("cch list"))
        XCTAssertTrue(Command.ParseError.badAccount("工作号").description.contains("环境 ID"))
        XCTAssertTrue(Command.ParseError.badAccount("工作号").description.contains("cch list"))
    }

    func testPluginUseOutputNamesStashedSettingsOnlyWhenReported() throws {
        let command = PluginCommand.use("hello-http", accountFlag: "fixture")
        let summary = "本机 Claude Code 已配置为使用 fixture 的 hello-http"
        var fields: [String: Any] = ["account": "fixture", "plugin": "hello-http", "waiting_for_vm": false]
        // An App that predates the field, or nothing stashed.
        XCTAssertEqual(try command.render(XCTUnwrap(ControlResponse.parse(ControlResponse.ok(fields)))), summary)
        fields["stashed_keys"] = []
        XCTAssertEqual(try command.render(XCTUnwrap(ControlResponse.parse(ControlResponse.ok(fields)))), summary)
        fields["stashed_keys"] = ["ANTHROPIC_DEFAULT_OPUS_MODEL", "modelPicker"]
        XCTAssertEqual(try command.render(XCTUnwrap(ControlResponse.parse(ControlResponse.ok(fields)))),
                       summary + "\n已暂存 2 项模型设置，停止使用时自动还原：ANTHROPIC_DEFAULT_OPUS_MODEL、modelPicker")
        XCTAssertEqual(PluginCommand.unuseOutput(keptKeys: ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_DEFAULT_OPUS_MODEL", "model"]),
                       "本机 Claude Code 扩展已取消使用\n已被手动修改，未还原：ANTHROPIC_AUTH_TOKEN、ANTHROPIC_DEFAULT_OPUS_MODEL、model")
    }

    func testPluginRenderLocalizesAllEnumsWithoutRawEnglishTokens() throws {
        let allPhases: [PluginPhase] = [
            .removing, .settingsUnreadable, .notAllowed, .paused, .stopped, .waitingVM,
            .starting, .restartRequired, .storeUnavailable, .unsupported, .portInUse,
            .failed, .unavailable, .running,
        ]
        let accounts = allPhases.enumerated().map { idx, phase in
            [
                "account": "acct-\(idx)",
                "enabled": phase != .stopped,
                "state": phase.rawValue,
            ] as [String: Any]
        }
        let reply = try XCTUnwrap(ControlResponse.parse(ControlResponse.ok(["plugins": [
            [
                "id": "hello-http", "name": "Hello HTTP", "version": "0.1.0",
                "source": "official", "state": "installed", "accounts": accounts,
            ],
            [
                "id": "local-ext", "name": "Local Ext", "version": "0.2.0",
                "source": "local", "state": "removing", "accounts": [],
            ],
        ]])))
        let listOut = try PluginCommand.list.render(reply)
        XCTAssertTrue(listOut.contains("官方"), listOut)
        XCTAssertTrue(listOut.contains("本地"), listOut)
        XCTAssertTrue(listOut.contains("已安装"), listOut)
        XCTAssertTrue(listOut.contains("移除中"), listOut)
        XCTAssertTrue(listOut.contains("开机后启动"), listOut)
        XCTAssertTrue(listOut.contains("需绑定独立网络"), listOut)
        XCTAssertTrue(listOut.contains("运行中"), listOut)
        for raw in ["official", "local", "installed", "removing", "waiting_vm", "not_allowed",
                    "settings_unreadable", "restart_required", "store_unavailable", "port_in_use",
                    "running", "stopped", "starting", "paused", "unsupported", "failed", "unavailable"] {
            XCTAssertFalse(listOut.contains("  \(raw)"), "Leaked raw enum \(raw) in:\n\(listOut)")
        }

        let onReply = try XCTUnwrap(ControlResponse.parse(ControlResponse.ok([
            "account": "chosen", "plugin": "hello-http", "state": "waiting_vm",
            "host": "127.0.0.1", "port": 43210, "listening": false,
        ])))
        let onOut = try PluginCommand.on("hello-http", accountFlag: "chosen").render(onReply)
        XCTAssertTrue(onOut.contains("开机后启动"), onOut)
        XCTAssertFalse(onOut.contains("waiting_vm"), onOut)
    }

    func testShellWarningNamesConnectionAndModelVariables() {
        XCTAssertNil(PluginCommand.shellWarning(environment: ["PATH": "/bin", "model": "opus", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "1"]))
        let onlyAPIKey = PluginCommand.shellWarning(environment: ["ANTHROPIC_API_KEY": "x"])
        XCTAssertEqual(onlyAPIKey,
                       "当前 shell 已设置 ANTHROPIC_API_KEY。启动环境可能覆盖设置；ANTHROPIC_API_KEY 也可能与新令牌冲突。")
        let withoutAPIKey = PluginCommand.shellWarning(environment: ["ANTHROPIC_MODEL": "x", "ANTHROPIC_BASE_URL": "x",
                                                                     "ANTHROPIC_DEFAULT_OPUS_MODEL": "x", "PATH": "/bin"])
        XCTAssertEqual(withoutAPIKey,
                       "当前 shell 已设置 ANTHROPIC_BASE_URL、ANTHROPIC_DEFAULT_OPUS_MODEL、ANTHROPIC_MODEL。启动环境可能覆盖设置；其中模型相关变量会绕过已暂存的设置。")
        XCTAssertFalse(withoutAPIKey?.contains("ANTHROPIC_API_KEY") ?? true)
        let onlyBaseURL = PluginCommand.shellWarning(environment: ["ANTHROPIC_BASE_URL": "x"])
        XCTAssertEqual(onlyBaseURL, "当前 shell 已设置 ANTHROPIC_BASE_URL。启动环境可能覆盖设置。")
        XCTAssertFalse(onlyBaseURL?.contains("ANTHROPIC_API_KEY") ?? true)
    }

    func testClaudeEntryPointsForwardPluginLikeArguments() throws {
        let args = ["plugin", "on", "hello-http", "-a", "fixture"]
        for argv in [["cch", "claude"] + args, ["cch-claude"] + args] {
            let invocation = try Command.Invocation(argv: argv, environment: ["CCH_ACCOUNT": "chosen"],
                                                    stdinIsTTY: false, stdoutIsTTY: false)
            XCTAssertEqual(invocation.accountOverride, id("chosen"))
            XCTAssertEqual(invocation.command, .claude(args))
            XCTAssertEqual(invocation.session(cols: 80, rows: 24, hostCwd: "/fixture")?.exec, ["claude"] + args)
        }
    }

    func testCopiedCommandAttachesToStoredAccount() throws {
        let accountIDs = ["claude", "list", "ls", "start", "stop", "ssh-proxy", "attach", "use", "help",
                          "plugin", "p", "work-01", "12345678901234567890123456789012"]
        for raw in accountIDs {
            let stored = try JSONDecoder().decode(AccountID.self, from: Data("\"\(raw)\"".utf8))
            let words = stored.cliAttachCommand.split(separator: " ").map(String.init)
            XCTAssertEqual(words.first, "cch", raw)
            XCTAssertEqual(Command.parse(Array(words.dropFirst())), .success(.attach(stored, exec: [])), raw)
        }
    }

    func testDefaultAccountCommands() throws {
        XCTAssertEqual(try Command.parse(["use"]).get(), .use(nil))
        XCTAssertEqual(try Command.parse(["use", "cc01"]).get(), .use(id("cc01")))
        XCTAssertEqual(Command.parse(["use", "Bad"]), .failure(.badAccount("Bad")))
        XCTAssertEqual(Command.parse(["use", "a", "b"]), .failure(.unexpected("b")))
        XCTAssertEqual(try Command.parse(["claude"]).get(), .claude([]))
        XCTAssertEqual(try Command.parse(["claude", "-c", "--model", "x"]).get(), .claude(["-c", "--model", "x"]))
        XCTAssertEqual(try Command.parse(["claude", "--", "--help"]).get(), .claude(["--", "--help"]))
        // Accounts literally named `use` / `claude` stay reachable through `attach`.
        XCTAssertEqual(try Command.parse(["attach", "claude"]).get(), .attach(id("claude"), exec: []))

        XCTAssertEqual(Command.use(id("cc01")).request(cols: 80, rows: 24, cwd: nil), .setDefault(id("cc01")))
        XCTAssertEqual(Command.use(nil).request(cols: 80, rows: 24, cwd: nil), .getDefault)
        XCTAssertEqual(Command.claude(["-c"]).request(cols: 80, rows: 24, cwd: nil), .getDefault)
        let attach = Command.claudeAttach(id("cc01"), args: ["-c"], cols: 120, rows: 40, cwd: "/Users/x/p")
        XCTAssertEqual(attach, .attach(id("cc01"), cols: 120, rows: 40, cwd: "/Users/x/p", exec: ["claude", "-c"]))
        XCTAssertEqual(try ControlRequest.parse(attach.line().dropLast()).get(), attach)
        XCTAssertEqual(try ControlRequest.parse(ControlRequest.setDefault(id("cc01")).line().dropLast()).get(), .setDefault(id("cc01")))
    }

    func testRequestCarriesCwdAndClampsSize() throws {
        let r = Command.attach(id("cc01"), exec: ["bash"]).request(cols: 5000, rows: 0, cwd: "/Users/x/code")
        XCTAssertEqual(r, .attach(id("cc01"), cols: 1000, rows: 1, cwd: "/Users/x/code", exec: ["bash"]))
        let parsed = try ControlRequest.parse(r!.line().dropLast()).get()
        XCTAssertEqual(parsed, r)
        XCTAssertNil(Command.help.request(cols: 80, rows: 24, cwd: nil))
    }

    func testDevSocketLocatorNeverReachesTheReleaseRoot() {
        let dev = SocketLocator.candidates(environment: [:], devBuild: true)
        XCTAssertEqual(dev, [CCHPaths.resolve(environment: [:], devBuild: true).controlSocket.path])
        XCTAssertTrue(dev[0].hasSuffix("/Library/Application Support/cchouse-dev/run/control.sock"), dev[0])
        XCTAssertEqual(SocketLocator.candidates(environment: ["CCHOUSE_HOME": "/tmp/d"], devBuild: true), ["/tmp/d/run/control.sock"])
        let release = SocketLocator.candidates(environment: [:], devBuild: false)
        XCTAssertEqual(release, SocketLocator.candidates(environment: [:]))
        XCTAssertTrue(release[0].hasSuffix("/Library/Application Support/cchouse/run/control.sock"), release[0])
        XCTAssertTrue(release.contains { $0.hasSuffix("/.cchouse/run/control.sock") })
    }

    func testSocketLocator() {
        XCTAssertEqual(SocketLocator.candidates(environment: ["CCHOUSE_HOME": "/tmp/cch-test"]), ["/tmp/cch-test/run/control.sock"])
        let def = SocketLocator.candidates(environment: ["HOME": NSHomeDirectory()])
        XCTAssertTrue(def[0].hasSuffix("Library/Application Support/cchouse/run/control.sock"), def[0])
        XCTAssertTrue(def.contains { $0.hasSuffix(".cchouse/run/control.sock") })
    }

    func testListFormat() {
        let rows = [AccountSummary(id: "cc01", displayName: "cc01", state: .online),
                    AccountSummary(id: "work", displayName: "工作号", state: .pausedDisconnected)]
        XCTAssertEqual(ListFormat.render(rows), "cc01  在线\nwork  已暂停联网  工作号")
        XCTAssertEqual(ListFormat.render(rows, defaultAccount: "cc01"), "cc01  在线（默认）\nwork  已暂停联网  工作号")
        XCTAssertEqual(ListFormat.render(rows, defaultAccount: "work"), "cc01  在线\nwork  已暂停联网  工作号（默认）")
    }

    func testUseFormatOmitsSpaceAfterFullWidthClosingParen() {
        XCTAssertEqual(UseFormat.set(account: "work", displayName: "work"), "已将 work 设为默认环境（cch claude）")
        XCTAssertEqual(UseFormat.set(account: "work", displayName: "工作号"), "已将 work（工作号）设为默认环境（cch claude）")
        XCTAssertFalse(UseFormat.set(account: "work", displayName: "工作号").contains("） "))
        XCTAssertEqual(UseFormat.show(account: "work", displayName: "work"), "默认环境：work")
        XCTAssertEqual(UseFormat.show(account: "work", displayName: "工作号"), "默认环境：work（工作号）")
    }

    func testRenamedDisplayNameKeepsCopiedCommandAndCLIResolution() throws {
        let account = id("account-1")
        let copiedWords = account.cliAttachCommand.split(separator: " ").map(String.init)
        XCTAssertEqual(copiedWords, ["cch", "attach", "account-1"])
        XCTAssertEqual(try Command.parse(Array(copiedWords.dropFirst())).get(), .attach(account, exec: []))
        XCTAssertEqual(try Command.parse(["account-1", "--", "claude", "-c"]).get(),
                       .attach(account, exec: ["claude", "-c"]))
        XCTAssertEqual(try Command.parse(["use", "account-1"]).get(), .use(account))

        let listLine = ListFormat.render([AccountSummary(id: account.rawValue, displayName: "客户项目", state: .online)])
        XCTAssertEqual(listLine, "account-1  在线  客户项目")
        let defaultResp = try XCTUnwrap(ControlResponse.parse(
            ControlResponse.defaultAccount(AccountSummary(id: account.rawValue, displayName: "客户项目", state: .online),
                                           accountCount: 1)))
        XCTAssertEqual(defaultResp.account, "account-1")
        XCTAssertEqual(defaultResp.displayName, "客户项目")
    }

    func testListTransitionsAndLegacyFallback() throws {
        let response = Data(#"""
        {"ok":true,"accounts":[
          {"id":"aa","state":"stopped","lifecycle":"starting","display_name":"工作"},
          {"id":"bb","state":"stopped","lifecycle":"stopping"},
          {"id":"cc","state":"stopped"},
          {"id":"dd","state":"paused_disconnected","lifecycle":"running"},
          {"id":"ee","state":"offline","lifecycle":"future"}
        ]}
        """#.utf8)
        let rows = try XCTUnwrap(ControlResponse.parse(response)).accounts
        XCTAssertEqual(rows.map(\.state), [.stopped, .stopped, .stopped, .pausedDisconnected, .offline])
        XCTAssertEqual(ListFormat.render(rows), "aa  启动中  工作\nbb  关机中\ncc  已关机\ndd  已暂停联网\nee  离线")
    }

    /// End-to-end against a fake control.sock: request line, OK, then PTY frames on the same socket.
    func testControlConnectionUpgrade() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("c.sock").path

        let lfd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: Array(path.utf8)); raw[path.utf8.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        listen(lfd, 1)
        defer { close(lfd) }

        let got = expectation(description: "server")
        var seen = Data()
        Thread.detachNewThread {
            let c = accept(lfd, nil, nil)
            var b: UInt8 = 0
            while read(c, &b, 1) == 1, b != 0x0A { seen.append(b) }
            IO.writeAll(c, ControlResponse.ok(["cwd": "/mnt/share/code"]))
            IO.writeAll(c, PTYFrame.data(Data("hi".utf8)).encoded())
            IO.writeAll(c, PTYFrame(.exit, Data("{\"code\":3}".utf8)).encoded())
            close(c)
            got.fulfill()
        }

        XCTAssertThrowsError(try ControlConnection.open(candidates: [dir.appendingPathComponent("none.sock").path]))
        let conn = try ControlConnection.open(candidates: [dir.appendingPathComponent("none.sock").path, path])
        let req = ControlRequest.attach(id("cc01"), cols: 80, rows: 24, cwd: "/Users/x/code", exec: [])
        XCTAssertTrue(try conn.request(req).ok)
        var dec = PTYFrameDecoder()
        var frames: [PTYFrame] = []
        while let d = IO.read(conn.fd) { frames += try dec.feed(d) }
        wait(for: [got], timeout: 5)
        XCTAssertEqual(try ControlRequest.parse(seen).get(), req)
        XCTAssertEqual(frames.map(\.kind), [.data, .exit])
        XCTAssertEqual(frames.last?.exitCode, 3)
    }

    func testServerErrorSurfaces() {
        let e = ClientError.server("环境不存在：x", code: "not_found")
        XCTAssertEqual(e.description, "环境不存在：x")
    }

    func testAutoLaunchPassesCCHouseHome() {
        let flag = ["--env", "CCH_LAUNCHED_BY_CLI=1"]
        XCTAssertEqual(AppLauncher.openArguments(environment: [:]), ["-g"] + flag + ["-b", "com.cchouse.app"])
        XCTAssertEqual(AppLauncher.openArguments(environment: ["CCHOUSE_HOME": ""]), ["-g"] + flag + ["-b", "com.cchouse.app"])
        // A custom HOME gets its own instance (-n) and the variable via --env (open does not inherit env).
        XCTAssertEqual(AppLauncher.openArguments(environment: ["CCHOUSE_HOME": "/tmp/x y"]),
                       ["-n", "-g", "--env", "CCHOUSE_HOME=/tmp/x y"] + flag + ["-b", "com.cchouse.app"])
    }

    func testAutoLaunchFromInsideABundleOpensThatBundle() {
        let flag = ["--env", "CCH_LAUNCHED_BY_CLI=1"]
        let dev = "/Users/me/src/app/build/cchouse-dev.app/Contents/Resources/bin/cch"
        XCTAssertEqual(AppLauncher.openArguments(environment: [:], executablePath: dev),
                       ["-g"] + flag + ["-a", "/Users/me/src/app/build/cchouse-dev.app"])
        XCTAssertEqual(AppLauncher.openArguments(environment: ["CCHOUSE_HOME": "/tmp/d"], executablePath: dev),
                       ["-n", "-g", "--env", "CCHOUSE_HOME=/tmp/d"] + flag + ["-a", "/Users/me/src/app/build/cchouse-dev.app"])
        XCTAssertEqual(AppLauncher.openArguments(environment: [:],
                                                 executablePath: "/Applications/cchouse.app/Contents/Resources/bin/cch"),
                       ["-g"] + flag + ["-a", "/Applications/cchouse.app"])
        // Outside a bundle (swift build, a copied binary, odd layouts): the registered release app, as before.
        for path in ["/Users/me/src/cli/.build/debug/cch", "/usr/local/bin/cch", "cch",
                     "/Contents/Resources/bin/cch", "/x/.app/Contents/Resources/bin/cch",
                     "/x/cchouse.app/Contents/Resources/bin/cch-nethelper", "/x/cchouse.app/Contents/MacOS/cch",
                     "/x/cchouse/Contents/Resources/bin/cch"] {
            XCTAssertNil(AppLauncher.hostApp(ofExecutable: path), path)
            XCTAssertEqual(AppLauncher.openArguments(environment: [:], executablePath: path),
                           ["-g"] + flag + ["-b", "com.cchouse.app"], path)
        }
    }

    func testOfflineAccountListedAsOffline() {
        let s = ListFormat.render([AccountSummary(id: "lab", displayName: "lab", state: .offline)])
        XCTAssertTrue(s.contains("离线"), s)
    }

    func testNoDefaultAccountDistinguishesEmptyList() throws {
        // Fresh environment (0 accounts): guide user to open cchouse, set up runtime, and create the first account.
        let emptyResp = try XCTUnwrap(ControlResponse.parse(ControlResponse.defaultAccount(nil, accountCount: 0)))
        XCTAssertNil(emptyResp.account)
        XCTAssertEqual(emptyResp.accountCount, 0)
        let emptyClaude = DefaultAccountHint.forClaude(accountCount: emptyResp.accountCount)
        XCTAssertTrue(emptyClaude.contains("还没有环境"), emptyClaude)
        XCTAssertTrue(emptyClaude.contains("cchouse"), emptyClaude)
        XCTAssertTrue(emptyClaude.contains("完成准备"), emptyClaude)
        XCTAssertFalse(emptyClaude.contains("运行环境"), emptyClaude)
        XCTAssertFalse(emptyClaude.contains("cch use"), emptyClaude)
        let emptyUse = DefaultAccountHint.forUse(accountCount: emptyResp.accountCount)
        XCTAssertTrue(emptyUse.contains("还没有环境"), emptyUse)
        XCTAssertFalse(emptyUse.contains("cch use"), emptyUse)

        // Existing accounts without default (or older app without account_count): keep existing guidance.
        let existingResp = try XCTUnwrap(ControlResponse.parse(ControlResponse.defaultAccount(nil, accountCount: 2)))
        XCTAssertEqual(existingResp.accountCount, 2)
        XCTAssertEqual(DefaultAccountHint.forClaude(accountCount: existingResp.accountCount),
                       "尚未设置默认环境：先运行 cch use <环境 ID>（运行 cch list 查看），或在 cchouse 环境菜单点「设为命令行默认环境」。")
        XCTAssertEqual(DefaultAccountHint.forUse(accountCount: existingResp.accountCount),
                       "尚未设置默认环境。用 cch use <环境 ID> 设置（运行 cch list 查看）。")
        XCTAssertEqual(DefaultAccountHint.forClaude(accountCount: nil),
                       "尚未设置默认环境：先运行 cch use <环境 ID>（运行 cch list 查看），或在 cchouse 环境菜单点「设为命令行默认环境」。")
    }

    func testEmptyListAsksToFinishSetupBeforeCreating() {
        // The app cannot create an environment until its components are ready.
        XCTAssertEqual(ListFormat.render([]), "还没有环境。请先打开 cchouse 完成准备并创建第一个环境。")
    }

    func testStartFormatReflectsOfflineState() throws {
        // ControlServer already replies with {"ok":true,"state":"offline"} for offline accounts.
        let offlineLine = ControlResponse.ok(["state": AccountPhase.offline.rawValue])
        let parsedOffline = try XCTUnwrap(ControlResponse.parse(offlineLine))
        XCTAssertEqual(parsedOffline.state, .offline)
        let offlineOut = StartFormat.render(id: id("qa-offline"), state: parsedOffline.state)
        XCTAssertEqual(offlineOut, "qa-offline 已启动 · 离线")
        XCTAssertFalse(offlineOut.contains("在线"), offlineOut)
        XCTAssertFalse(offlineOut.contains("未联网"), offlineOut)

        let onlineLine = ControlResponse.ok(["state": AccountPhase.online.rawValue])
        let parsedOnline = try XCTUnwrap(ControlResponse.parse(onlineLine))
        XCTAssertEqual(parsedOnline.state, .online)
        XCTAssertEqual(StartFormat.render(id: id("cc01"), state: parsedOnline.state), "cc01 在线")

        XCTAssertEqual(StartFormat.render(id: id("work"), state: .pausedDisconnected), "work 已暂停联网")
        XCTAssertEqual(StartFormat.render(id: id("legacy"), state: nil), "legacy 已开机")
    }

    func testUnsharedCwdNotice() {
        XCTAssertEqual(AttachHint.cwdNotice(sentCwd: "/Users/x/notes", guestCwd: nil), "提示：当前目录未共享，已在环境的家目录（~）运行")
        XCTAssertNil(AttachHint.cwdNotice(sentCwd: "/Users/x/app", guestCwd: "/home/claude/share/app"))
        XCTAssertNil(AttachHint.cwdNotice(sentCwd: nil, guestCwd: nil))
        XCTAssertNil(AttachHint.cwdNotice(sentCwd: "", guestCwd: nil))
        // The app's own explanation wins (home directory, credential folder, "n").
        XCTAssertEqual(AttachHint.cwdNotice(sentCwd: "/Users/x", guestCwd: nil, serverNotice: "「~」是你的整个家目录"), "「~」是你的整个家目录")
        XCTAssertNil(AttachHint.cwdNotice(sentCwd: "/Users/x/app", guestCwd: "/home/claude/share/app", serverNotice: ""))
    }

    func testAttachHintNoLongerMentionsAWindow() {
        XCTAssertEqual(AttachHint.waitingForBoot, "正在启动环境…")
        XCTAssertFalse(AttachHint.waitingForBoot.contains("窗口"))
        XCTAssertLessThanOrEqual(AttachHint.delay, 3)
    }

    // MARK: v0.1.2 「共享当前目录？[Y/n]」

    func testSharePromptAnswers() {
        for yes in ["", "\n", "y", "Y", "yes", " YES ", "是", "好", "共享"] { XCTAssertTrue(SharePrompt.accepts(yes), yes) }
        for no in [nil, "n", "N", "no", "否", "q", "yy"] as [String?] { XCTAssertFalse(SharePrompt.accepts(no), no ?? "EOF") }
        let q = SharePrompt.question(path: "~/code/app", account: "work")
        XCTAssertTrue(q.contains("~/code/app") && q.contains("work") && q.hasSuffix("[Y/n] "), q)
        let ni = SharePrompt.nonInteractive(path: "~/code/app", account: "work")
        XCTAssertTrue(ni.contains("不是交互式终端") && ni.contains("「文件夹访问」"), ni)
        XCTAssertTrue(ni.contains("运行 cch attach work 确认共享"), "bare cch only prints help: \(ni)")
    }

    func testAttachRequestCarriesShareAnswer() throws {
        let identity = FolderIdentity(dev: 16_777_234, ino: UInt64(Int64.max) + 7)
        let cmd = Command.attach(id("cc01"), exec: ["claude"])
        for share in [AttachShare.ask, .skip, .allow(identity)] {
            let req = try XCTUnwrap(cmd.request(cols: 80, rows: 24, cwd: "/Users/x/code", share: share))
            XCTAssertEqual(try ControlRequest.parse(req.line()).get(), req)
            guard case .attach(_, _, _, let cwd, _, let sent) = req else { return XCTFail("\(req)") }
            XCTAssertEqual(sent, share)
            XCTAssertEqual(cwd, share == .skip ? nil : "/Users/x/code")
        }
        // Default: ask (no share field on the wire).
        let first = try XCTUnwrap(cmd.request(cols: 80, rows: 24, cwd: "/x"))
        XCTAssertFalse(String(decoding: first.line(), as: UTF8.self).contains("share"))
        let decline = SharePrompt.reply("n", identity: identity)
        let retry = Command.claudeAttach(id("cc01"), args: ["-c"], cols: 80, rows: 24, cwd: "/x", share: decline)
        XCTAssertEqual(try ControlRequest.parse(retry.line()).get(),
                       .attach(id("cc01"), cols: 80, rows: 24, cwd: nil, exec: ["claude", "-c"], share: .skip))
        XCTAssertEqual(SharePrompt.reply("y", identity: identity), .allow(identity))
    }

    func testCandidateSocketRequiresExpectedPeerPID() throws {
        let path = "/tmp/cch-peer-\(UUID().uuidString)"
        defer { unlink(path) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 2), 0)
        XCTAssertNoThrow(try ControlConnection.open(candidates: [path], expectedPeerPID: getpid()))
        XCTAssertThrowsError(try ControlConnection.open(candidates: [path], expectedPeerPID: getpid() + 1))
    }

    /// `folder_unshared` becomes a typed error carrying what `cch` needs to ask and retry.
    func testFolderUnsharedResponseIsTyped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("c.sock").path
        let lfd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: Array(path.utf8)); raw[path.utf8.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        listen(lfd, 2)
        defer { close(lfd) }
        let identity = FolderIdentity(dev: 1, ino: 42)
        let served = expectation(description: "server")
        Thread.detachNewThread {
            for reply in [ControlResponse.error("当前目录未共享", code: "folder_unshared",
                                                extra: ["folder_path": "~/code/app", "share_token": AttachShare.token(identity)]),
                          ControlResponse.error("当前目录未共享", code: "folder_unshared", extra: ["folder_path": "~/code/app"])] {
                let c = accept(lfd, nil, nil)
                var b: UInt8 = 0
                while read(c, &b, 1) == 1, b != 0x0A {}
                IO.writeAll(c, reply)
                close(c)
            }
            served.fulfill()
        }
        let req = ControlRequest.attach(id("cc01"), cols: 80, rows: 24, cwd: "/Users/x/code/app", exec: [])
        XCTAssertThrowsError(try ControlConnection(path: path).request(req)) { e in
            guard case ClientError.folderUnshared(let p, let i, let readOnly, let warn, _) = e else { return XCTFail("\(e)") }
            XCTAssertFalse(readOnly)
            XCTAssertFalse(warn)
            XCTAssertEqual(p, "~/code/app")
            XCTAssertEqual(i, identity)
        }
        // No usable token: a plain server error (never an `allow` with a made-up identity).
        XCTAssertThrowsError(try ControlConnection(path: path).request(req)) { e in
            guard case ClientError.server(_, let code) = e else { return XCTFail("\(e)") }
            XCTAssertEqual(code, "folder_unshared")
        }
        wait(for: [served], timeout: 5)
    }

    /// HR-3: Plugin IDs are capped at 27 bytes (`cchp-<id>` <= 32 byte Linux username limit),
    /// while account IDs passed via `-a` still allow up to 32 bytes.
    func testPluginIDLengthLimitIs27WhileAccountIDAllows32() throws {
        let maxPluginID = String(repeating: "a", count: 27)
        let tooLongPluginID = String(repeating: "a", count: 28)
        let maxAccountID = String(repeating: "b", count: 32)

        XCTAssertEqual(try Command.parse(["plugin", "on", maxPluginID, "-a", maxAccountID]).get(),
                       .plugin(.on(maxPluginID, accountFlag: maxAccountID)))
        XCTAssertEqual(try Command.parse(["plugin", "off", maxPluginID, "-a", maxAccountID]).get(),
                       .plugin(.off(maxPluginID, accountFlag: maxAccountID)))
        XCTAssertEqual(try Command.parse(["plugin", "use", maxPluginID, "-a", maxAccountID]).get(),
                       .plugin(.use(maxPluginID, accountFlag: maxAccountID)))
        XCTAssertEqual(try Command.parse(["plugin", "rm", maxPluginID]).get(),
                       .plugin(.remove(maxPluginID)))

        for verb in ["on", "off", "use", "rm"] {
            let result = Command.parse(["plugin", verb, tooLongPluginID])
            guard case .failure(.invalidOption(let message)) = result else {
                return XCTFail("Expected 28-byte plugin ID to be rejected for \(verb): \(result)")
            }
            XCTAssertTrue(message.contains("27"), "Expected 27-char limit in message: \(message)")
        }
    }
}
