import CCHCLI
import CCHCore
import Darwin
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
signal(SIGPIPE, SIG_IGN)

func fail(_ message: String, code: Int32 = 1) -> Never {
    CLIOutput.diagnostic(message)
    exit(code)
}

let environment = ProcessInfo.processInfo.environment
let stdinTTY = isatty(STDIN_FILENO) == 1
let stdoutTTY = isatty(STDOUT_FILENO) == 1
let invocation: Command.Invocation
do {
    invocation = try Command.Invocation(argv: CommandLine.arguments, environment: environment,
                                        stdinIsTTY: stdinTTY, stdoutIsTTY: stdoutTTY)
} catch {
    let isPlugin = CommandLine.arguments.dropFirst().first.map { $0 == "plugin" || $0 == "p" } ?? false
    fail("\(error)\n\n\(isPlugin ? PluginCommand.usage : Command.usage)", code: 2)
}
let command = invocation.command
if command == .help { print(Command.usage); exit(0) }
if command == .version { print(CLIVersion.current()); exit(0) }
if case .plugin(.help) = command { print(PluginCommand.usage); exit(0) }

let socketPaths = SocketLocator.candidates(environment: environment)
if let refusal = CCHPaths.devRootRefusal(environment: environment) {
    if case .plugin = command { fail(refusal) }
    fail(refusal, code: 125)
}

let candidatePID = environment["CCH_EXPECT_APP_PID"]
let expectedPeer = candidatePID.flatMap(pid_t.init)
if candidatePID != nil && (expectedPeer ?? 0) <= 0 { fail("CCH_EXPECT_APP_PID 无效", code: 2) }

func connectIfRunning() throws -> ControlConnection {
    try ControlConnection.open(candidates: socketPaths, expectedPeerPID: expectedPeer)
}

/// Connect to the running app or launch it once. Version probes use only connectIfRunning.
func connect(code: Int32 = 1) -> ControlConnection {
    do {
        return try connectIfRunning()
    } catch ClientError.notRunning {
        if command == .list || command == .plugin(.list) || expectedPeer != nil { fail("cchouse 未运行，请先打开 cchouse.app。", code: code) }
        if let refusal = DataLayout.check(CCHPaths.resolve(environment: environment).root) {
            fail("\(refusal)", code: code)
        }
        if isatty(STDERR_FILENO) == 1 { CLIOutput.diagnostic("正在启动 cchouse…") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        let me = Bundle.main.executableURL?.resolvingSymlinksInPath().path
        process.arguments = AppLauncher.openArguments(environment: environment, executablePath: me)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch { fail("无法打开 cchouse.app", code: code) }
        guard process.terminationStatus == 0 else { fail("无法打开 cchouse.app", code: code) }
        do {
            if let connection = try ControlConnection.waitUntilRunning(attempt: connectIfRunning) {
                return connection
            }
        } catch {
            fail("\(error)", code: code)
        }
        fail("无法启动 cchouse，请先手动打开 cchouse.app 后重试。", code: code)
    } catch {
        fail("\(error)", code: code)
    }
}

func cachedVersion() -> Never {
    let paths = CCHPaths.resolve(environment: environment)
    guard let version = ClaudeCacheVerification.verifiedCurrent(in: paths) else {
        fail("没有已校验的 Claude Code 版本缓存。请在 cchouse 中准备系统组件或启动目标环境。", code: 125)
    }
    guard CLIOutput.write(Data("\(version) (Claude Code)\n".utf8), to: STDOUT_FILENO) else {
        fail("无法写出 Claude Code 版本", code: 125)
    }
    exit(0)
}

func runAttach(_ account: AccountID) -> Never {
    let size = RawTTY.size()
    let cwd = FileManager.default.currentDirectoryPath
    guard var session = invocation.session(cols: size.cols, rows: size.rows, hostCwd: cwd) else {
        fail("缺少会话参数", code: 2)
    }
    var answered = false
    while true {
        let connection: ControlConnection
        if session.isVersionProbe {
            do { connection = try connectIfRunning() }
            catch ClientError.notRunning, ClientError.socketPathTooLong { cachedVersion() }
            catch { fail("\(error)", code: 125) }
        } else {
            connection = connect(code: 125)
        }

        let hint: (() -> Void)? = session.tty && isatty(STDERR_FILENO) == 1 ? {
            CLIOutput.diagnostic(AttachHint.waitingForBoot)
        } : nil
        do {
            // Align with ControlServer's upgrade-aware handshake window (660 s upgrade + 70 s boot);
            // normal non-upgrading handshakes still time out on the server at 70 s.
            let response = try connection.request(.attachV2(account, session), timeout: session.isVersionProbe ? 5 : 750, onWait: hint)
            var required = Set(AttachV2.baseCaps + session.requiredCaps)
            if case .host = session.cwd, session.share != .skip { required.insert("share_fence") }
            guard response.mode == (session.tty ? "pty" : "pipe"), let caps = response.caps,
                  required.isSubset(of: Set(caps)), let reap = response.cgroupReap,
                  !required.contains(AttachV2.requireCgroupReap) || reap else {
                fail("cchouse 返回了不兼容的会话确认，请升级 cchouse 并重启环境。", code: 125)
            }
            if let notice = response.notice, !notice.isEmpty, session.tty, isatty(STDERR_FILENO) == 1 {
                CLIOutput.diagnostic(notice)
            }
            let pasteHandler = response.pasteToken.map { connection.clipboardPasteHandler(account: account, token: $0) }
            let driver = AttachSession(socket: connection.fd, tty: session.tty, stdin: session.stdin, pasteHandler: pasteHandler)
            let result = withExtendedLifetime(connection) { driver.run() }
            exit(result)
        } catch ClientError.folderUnshared(let path, let identity, let readOnly, let warn, _) where !answered {
            guard session.tty, stdinTTY, isatty(STDERR_FILENO) == 1 else {
                fail(SharePrompt.nonInteractive(path: path, account: account.rawValue), code: 3)
            }
            answered = true
            let question = SharePrompt.question(path: path, account: account.rawValue, readOnly: readOnly, interruptWarning: warn)
            guard CLIOutput.write(Data(question.utf8), to: STDERR_FILENO) else {
                fail("无法显示共享确认", code: 125)
            }
            session.share = SharePrompt.reply(readLine(strippingNewline: true), identity: identity, readOnly: readOnly)
        } catch ClientError.server(_, code: let code) where session.isVersionProbe && (code == "not_running" || code == "busy") {
            cachedVersion()
        } catch ClientError.server(let message, let code) {
            if code == "unsupported" || (code == "bad_request" && message == "unknown cmd attach_v2") {
                fail("当前 cchouse 或环境不支持所需会话协议，请升级 cchouse 并重启环境。", code: 125)
            }
            fail(message, code: code == "folder_unshared" ? 3 : 125)
        } catch {
            fail("\(error)", code: 125)
        }
    }
}

switch command {
case .claude:
    if invocation.isVersionProbe {
        do {
            let discovery = try connectIfRunning()
            let defaultAccount = invocation.accountOverride == nil ? try discovery.request(.getDefault, timeout: 1.5) : nil
            let id = invocation.accountOverride ?? defaultAccount?.account.flatMap(AccountID.init)
            guard let id else { cachedVersion() }
            let accounts: [AccountSummary]
            if invocation.accountOverride != nil {
                accounts = try discovery.request(.list, timeout: 1.5).accounts
            } else {
                accounts = try connectIfRunning().request(.list, timeout: 1.5).accounts
            }
            guard let account = accounts.first(where: { $0.id == id.rawValue }) else {
                if invocation.accountOverride != nil { fail("CCH_ACCOUNT 指定的环境不存在。", code: 125) }
                cachedVersion()
            }
            if account.state == .stopped { cachedVersion() }
            runAttach(id)
        } catch ClientError.notRunning, ClientError.socketPathTooLong {
            cachedVersion()
        } catch { fail("\(error)", code: 125) }
    }
    if let account = invocation.accountOverride { runAttach(account) }
    do {
        let response = try connect(code: 125).request(.getDefault, timeout: 5)
        guard let raw = response.account, let account = AccountID(raw) else {
            fail(DefaultAccountHint.forClaude(accountCount: response.accountCount), code: 125)
        }
        runAttach(account)
    } catch { fail("\(error)", code: 125) }
case .attach(let account, _):
    runAttach(account)
case .plugin(let plugin):
    var sentRequest: ControlRequest?
    do {
        let request = try plugin.request(cwd: FileManager.default.currentDirectoryPath,
                                         envAccount: invocation.accountOverride?.rawValue)
        sentRequest = request
        let connection: ControlConnection
        if plugin == .unuse {
            do { connection = try connectIfRunning() }
            catch ClientError.notRunning where expectedPeer == nil {
                let result = try PluginHostActivation(paths: CCHPaths.resolve(environment: environment)).unuse()
                print(PluginCommand.unuseOutput(keptKeys: result?.keptKeys ?? []))
                exit(0)
            }
        } else {
            connection = connect()
        }
        if case .use = plugin { CLIOutput.diagnostic("正在测试并接入，最多等待 50 秒。会发一条短消息，可能计费。") }
        let response = try connection.request(request)
        print(try plugin.render(response))
        if case .use = plugin, let warning = PluginCommand.shellWarning(environment: environment) {
            CLIOutput.diagnostic(warning)
        }
        exit(0)
    } catch let error as Command.ParseError {
        fail("\(error)\n\n\(PluginCommand.usage)", code: 2)
    } catch let error as ClientError {
        if case .accountAmbiguous = error { fail(error.description, code: 2) }
        if case .server(let message, let code) = error, case .pluginAdd(let absolute) = sentRequest {
            fail(PluginCommand.describeAddError(path: absolute, serverMessage: message, code: code))
        }
        fail(error.description)
    } catch {
        fail("\(error)")
    }
default:
    break
}

guard let request = command.request() else { exit(0) }
let connection = connect()
do { try connection.send(request.line()) } catch { fail("\(error)") }

switch command {
case .list:
    do {
        let accounts = try connection.readResponse().accounts
        let defaultAccount = accounts.isEmpty ? nil : (try? connectIfRunning().request(.getDefault, timeout: 1.5).account)
        print(ListFormat.render(accounts, defaultAccount: defaultAccount))
    } catch { fail("\(error)") }
case .start(let id):
    if isatty(STDERR_FILENO) == 1 { CLIOutput.diagnostic("正在开机 \(id.rawValue)…") }
    do { let r = try connection.readResponse(); print(StartFormat.render(id: id, state: r.state)) } catch { fail("\(error)") }
case .stop(let id):
    do { _ = try connection.readResponse(); print("\(id.rawValue) 已关机") } catch { fail("\(error)") }
case .sshProxy:
    do { _ = try connection.readResponse() } catch { fail("\(error)") }
    let fd = connection.fd
    Thread.detachNewThread {
        while let data = IO.read(STDIN_FILENO) { if !IO.writeAll(fd, data) { break } }
        shutdown(fd, SHUT_WR)
    }
    while let data = IO.read(fd) { if !IO.writeAll(STDOUT_FILENO, data) { break } }
    withExtendedLifetime(connection) {}
case .use(let id):
    do {
        let response = try connection.readResponse()
        guard let account = response.account else {
            if id == nil { print(DefaultAccountHint.forUse(accountCount: response.accountCount)); exit(0) }
            fail("设置失败")
        }
        print(id == nil
              ? UseFormat.show(account: account, displayName: response.displayName)
              : UseFormat.set(account: account, displayName: response.displayName))
    } catch { fail("\(error)") }
case .help, .version, .attach, .claude, .plugin:
    break
}
