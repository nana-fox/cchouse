import Foundation

/// Why a first-use Claude Code install stopped (Issue #18). Read from the guest `claude` wrapper's own
/// lines: v0.1.1 images only print a generic failure (after `timeout 300`), newer ones say which.
enum ClaudeInstallFailure: Equatable {
    case timeout
    case offline
    case installerError(exitCode: Int?)
    case missingBinary
    case busy
    case generic

    /// Shown above the terminal next to 「重试安装」.
    var message: String {
        switch self {
        case .timeout:
            return "Claude Code 安装超时：下载时间过长。请确认账号网络稳定后重试安装。"
        case .offline:
            return "无法连接 Claude Code 官方安装服务。请先检查账号的节点和网络，再重试安装。"
        case .installerError(let code?):
            return "Claude Code 官方安装器返回错误（退出码 \(code)）。请稍后重试安装。"
        case .installerError(nil):
            return "Claude Code 官方安装器返回错误。请稍后重试安装。"
        case .missingBinary:
            return "安装器已结束，但没有生成可运行的 claude。请重试安装。"
        case .busy:
            return "Claude Code 正在另一个终端安装。请等那边完成后再重试。"
        case .generic:
            return "Claude Code 安装失败。请检查账号网络后重试安装。"
        }
    }
}

enum ClaudeInstallPhase: Equatable {
    case idle
    case installing(detail: String?)
    case failed(ClaudeInstallFailure)
}

/// Fixed wording of the terminal banner (kept here so tests can check it for jargon).
enum ClaudeInstallBanner {
    static let installingTitle = "正在安装 Claude Code…"
    static let installingHint = "首次运行需要先从官方渠道下载，通常需要几分钟，请保持终端打开。"
    static let retryTitle = "重试安装"
}

/// Pure state machine over the terminal's PTY output: strips escape sequences (state kept across
/// reads, so a sequence or a UTF-8 character split between frames is fine), cuts lines and classifies
/// the wrapper / installer / Claude Code messages. The clock is injected for the timeout heuristic.
struct ClaudeInstallMonitor {
    /// v0.1.1 wrappers run the installer under `timeout 300` and then print only a generic failure:
    /// one that comes this long after the install began is the timeout.
    static let timeoutHeuristic: TimeInterval = 280
    /// Longest line kept; longer runs (progress bars, TUI redraws) are classified in pieces.
    static let maxLine = 4096

    private(set) var phase: ClaudeInstallPhase = .idle
    private let now: () -> Date
    private var startedAt: Date?
    private var line: [UInt8] = []
    private var escape = Escape.none

    private enum Escape { case none, esc, csi, string, stringEsc }

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    var bufferedBytes: Int { line.count }

    mutating func feed(_ data: Data) {
        for b in data {
            switch escape {
            case .none:
                switch b {
                case 0x1B: escape = .esc
                case 0x0A, 0x0D: endLine()
                case 0x09: append(0x20)
                case 0x00..<0x20, 0x7F: break
                default: append(b)
                }
            case .esc:
                switch b {
                case UInt8(ascii: "["): escape = .csi
                case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"):
                    escape = .string
                default: escape = .none // two-byte escape
                }
            case .csi:
                if (0x40...0x7E).contains(b) {
                    escape = .none
                    if b != UInt8(ascii: "m") { endLine() } // cursor moves / clears split TUI text; colors don't
                }
            case .string:
                if b == 0x07 { escape = .none } else if b == 0x1B { escape = .stringEsc }
            case .stringEsc:
                escape = b == UInt8(ascii: "\\") ? .none : .string
            }
        }
        // TUI screens (welcome, theme, login method) often never end with a newline.
        if phase != .idle, !line.isEmpty, Self.isDone(String(decoding: line, as: UTF8.self)) { finish() }
    }

    /// `claude_status` result: once logged in, nothing is being installed.
    mutating func noteLoggedIn(_ loggedIn: Bool?) {
        if loggedIn == true { finish() }
    }

    /// Retry / new session: forget the previous run.
    mutating func reset() {
        finish()
        line = []
        escape = .none
    }

    private mutating func finish() {
        phase = .idle
        startedAt = nil
    }

    private mutating func append(_ b: UInt8) {
        line.append(b)
        if line.count >= Self.maxLine { endLine() }
    }

    private mutating func endLine() {
        guard !line.isEmpty else { return }
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        line.removeAll(keepingCapacity: true)
        if !text.isEmpty { classify(text) }
    }

    private mutating func classify(_ text: String) {
        if text.contains("正在另一个终端安装") {
            fail(.busy)
        } else if text.contains("无法连接 Claude Code 官方安装服务") {
            fail(.offline)
        } else if text.contains("Claude Code 安装超时") {
            fail(.timeout)
        } else if text.contains("官方安装器返回错误") {
            fail(.installerError(exitCode: Self.exitCode(text)))
        } else if text.contains("未生成可执行文件") {
            fail(.missingBinary)
        } else if text.contains("Claude Code 安装失败") || text.contains("Claude Code 安装版本配置缺失") {
            // A generic closing line after a specific one keeps the specific reason.
            if case .failed = phase { return }
            let long = startedAt.map { now().timeIntervalSince($0) >= Self.timeoutHeuristic } ?? false
            fail(long ? .timeout : .generic)
        } else if text.contains("正在从官方渠道安装 Claude Code") {
            begin(detail: nil)
        } else if text.hasPrefix("Installing Claude Code") {
            begin(detail: Self.detail(text))
        } else if phase != .idle, Self.isDone(text) {
            finish()
        }
    }

    private mutating func begin(detail: String?) {
        if case .installing(let old) = phase {
            phase = .installing(detail: detail ?? old)
        } else {
            startedAt = now()
            phase = .installing(detail: detail)
        }
    }

    private mutating func fail(_ f: ClaudeInstallFailure) {
        phase = .failed(f)
        startedAt = nil
    }

    private static let doneMarkers = ["Installation complete", "Welcome to Claude Code", "Choose the text style",
                                      "Select login method", "Claude account with subscription", "Claude Code 安装完成"]

    private static func isDone(_ text: String) -> Bool {
        doneMarkers.contains { text.contains($0) }
    }

    private static func exitCode(_ text: String) -> Int? {
        guard let r = text.range(of: #"退出码\s*-?[0-9]{1,5}"#, options: .regularExpression) else { return nil }
        return Int(text[r].drop { !$0.isNumber && $0 != "-" })
    }

    /// "Installing Claude Code native build 2.1.333..." → same, with an ellipsis, at most 80 characters.
    private static func detail(_ text: String) -> String {
        var s = text
        while s.hasSuffix(".") { s.removeLast() }
        if s.count > 80 { s = String(s.prefix(80)) }
        return s + "…"
    }
}
