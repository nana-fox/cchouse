import CCHCLI
import CCHCore
import Darwin
import Foundation

setvbuf(stdout, nil, _IONBF, 0)

func fail(_ msg: String, code: Int32 = 1) -> Never {
    RawTTY.restore()
    FileHandle.standardError.write(Data("cch: \(msg)\n".utf8))
    exit(code)
}

let usage = """
\(Command.usage)

交互式终端使用 raw TTY 模式，按键直接传给客机。管道输入结束时发送 Ctrl-D，客机在规范模式下将其解释为 EOF。
"""
let command: Command
switch Command.parse(Array(CommandLine.arguments.dropFirst())) {
case .success(let c): command = c
case .failure(let e): fail("\(e)\n\n\(usage)", code: 2)
}
if command == .help { print(usage); exit(0) }

/// Connects, launching cchouse.app once (up to ~15 s) when it is not running. `list` never launches it.
func connect() -> ControlConnection {
    let environment = ProcessInfo.processInfo.environment
    // A dev cch whose default root is a link (perhaps to the release root) touches nothing under it.
    if let refusal = CCHPaths.devRootRefusal(environment: environment) { fail(refusal) }
    let paths = SocketLocator.candidates(environment: environment)
    let candidatePID = environment["CCH_EXPECT_APP_PID"]
    let expectedPeer = candidatePID.flatMap(pid_t.init)
    if candidatePID != nil && (expectedPeer ?? 0) <= 0 { fail("invalid candidate App PID") }
    do {
        return try ControlConnection.open(candidates: paths, expectedPeerPID: expectedPeer)
    } catch ClientError.notRunning {
        if command == .list || expectedPeer != nil { fail("cchouse 未运行。") }
        FileHandle.standardError.write(Data("cch: 正在启动 cchouse…\n".utf8))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // Through the symlink 偏好设置 installs, to the bundle that holds this executable.
        let me = Bundle.main.executableURL?.resolvingSymlinksInPath().path
        p.arguments = AppLauncher.openArguments(environment: ProcessInfo.processInfo.environment, executablePath: me)
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        for _ in 0..<60 {
            usleep(250_000)
            if let c = try? ControlConnection.open(candidates: paths) { return c }
        }
        fail("无法启动 cchouse（找不到 \(paths[0])）")
    } catch {
        fail("\(error)")
    }
}

let size = RawTTY.size()
let cwd = FileManager.default.currentDirectoryPath
let req = command.request(cols: size.cols, rows: size.rows, cwd: cwd)!
let conn = connect()
do { try conn.send(req.line()) } catch { fail("\(error)") }

/// PTY session over an attach connection whose request line was already sent. `retry` builds the
/// same request with the answer to 「共享当前目录？」. Never returns: exits with the guest command's code.
func runAttach(_ first: ControlConnection, account: AccountID, retry: (AttachShare) -> ControlRequest) -> Never {
    var conn = first
    var answered = false
    while true {
        let hint = DispatchWorkItem {
            FileHandle.standardError.write(Data("cch: \(AttachHint.waitingForBoot)\n".utf8))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + AttachHint.delay, execute: hint)
        do {
            let r = try conn.readResponse()
            hint.cancel()
            if let notice = AttachHint.cwdNotice(sentCwd: cwd, guestCwd: r.cwd, serverNotice: r.notice) {
                FileHandle.standardError.write(Data("cch: \(notice)\n".utf8))
            }
            break
        } catch ClientError.folderUnshared(let path, let identity, _) where !answered {
            hint.cancel()
            answered = true
            guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else {
                fail(SharePrompt.nonInteractive(path: path, account: account.rawValue), code: 3)
            }
            FileHandle.standardError.write(Data("cch: \(SharePrompt.question(path: path, account: account.rawValue))".utf8))
            let share = SharePrompt.reply(readLine(strippingNewline: true), identity: identity)
            conn = connect()
            do { try conn.send(retry(share).line()) } catch { fail("\(error)") }
        } catch {
            hint.cancel()
            fail("\(error)")
        }
    }

    let fd = conn.fd
    let writeLock = NSLock()
    func sendFrame(_ f: PTYFrame) { writeLock.lock(); IO.writeAll(fd, f.encoded()); writeLock.unlock() }

    RawTTY.enable()

    // SIGWINCH → RESIZE.
    signal(SIGWINCH, SIG_IGN)
    let winch = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
    var last = size
    winch.setEventHandler {
        let s = RawTTY.size()
        guard s != last else { return }
        last = s
        sendFrame(.resize(cols: s.cols, rows: s.rows))
    }
    winch.resume()

    // stdin → DATA.
    let sendEOF = isatty(STDIN_FILENO) == 0
    Thread.detachNewThread {
        while let d = IO.read(STDIN_FILENO, max: 16 * 1024) { sendFrame(.data(d)) }
        if sendEOF {
            // In canonical mode the first Ctrl-D can release an unterminated line; the second signals EOF.
            sendFrame(.data(Data([0x04, 0x04])))
        }
    }

    // socket → stdout until EXIT / ERROR / EOF.
    var decoder = PTYFrameDecoder()
    while let chunk = IO.read(fd) {
        let frames: [PTYFrame]
        do { frames = try decoder.feed(chunk) } catch { fail("终端数据损坏：\(error)") }
        for f in frames {
            switch f.kind {
            case .data: IO.writeAll(STDOUT_FILENO, f.payload)
            case .exit: RawTTY.restore(); exit(Int32(truncatingIfNeeded: f.exitCode ?? 0))
            case .error: fail(f.errorMessage ?? "账号环境终端出错")
            case .open, .resize: break
            }
        }
    }
    _ = winch
    fail("与 \(account.rawValue) 的连接已断开", code: 255)
}

switch command {
case .help:
    exit(0)

case .list:
    do { print(ListFormat.render(try conn.readResponse().accounts)) } catch { fail("\(error)") }

case .start(let id):
    if isatty(STDERR_FILENO) == 1 { FileHandle.standardError.write(Data("正在开机 \(id.rawValue)…\n".utf8)) }
    do { let r = try conn.readResponse(); print(StartFormat.render(id: id, state: r.state)) } catch { fail("\(error)") }

case .stop(let id):
    do { _ = try conn.readResponse(); print("\(id.rawValue) 已关机") } catch { fail("\(error)") }

case .sshProxy:
    // Raw bytes both ways; ssh owns stdin/stdout. Half-close the socket when ssh closes its side.
    do { _ = try conn.readResponse() } catch { fail("\(error)") }
    let fd = conn.fd
    Thread.detachNewThread {
        while let d = IO.read(STDIN_FILENO) { if !IO.writeAll(fd, d) { break } }
        shutdown(fd, SHUT_WR)
    }
    while let d = IO.read(fd) { if !IO.writeAll(STDOUT_FILENO, d) { break } }
    exit(0)

case .use(let id):
    do {
        let r = try conn.readResponse()
        guard let def = r.account else {
            if id == nil { print(DefaultAccountHint.forUse(accountCount: r.accountCount)); exit(0) }
            fail("设置失败")
        }
        let name = (r.displayName ?? def) == def ? "" : "（\(r.displayName ?? "")）"
        print(id == nil ? "默认账号：\(def)\(name)" : "已将 \(def)\(name) 设为默认账号（cch claude）")
    } catch { fail("\(error)") }

case .claude(let args):
    let account: AccountID
    do {
        let r = try conn.readResponse()
        guard let raw = r.account, let id = AccountID(raw) else {
            fail(DefaultAccountHint.forClaude(accountCount: r.accountCount))
        }
        account = id
    } catch { fail("\(error)") }
    let attach = connect()
    let build = { (share: AttachShare) in
        Command.claudeAttach(account, args: args, cols: size.cols, rows: size.rows, cwd: cwd, share: share)
    }
    do { try attach.send(build(.ask).line()) } catch { fail("\(error)") }
    runAttach(attach, account: account, retry: build)

case .attach(let id, _):
    runAttach(conn, account: id) { share in command.request(cols: size.cols, rows: size.rows, cwd: cwd, share: share)! }
}
