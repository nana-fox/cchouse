import CCHCore
import Foundation
import Virtualization

/// Guest-side shell for 「升级环境（保留登录态）」: back up / restore `~/.claude` + `~/.claude.json` through a
/// temporary virtiofs subdirectory of the account share (`/mnt/share/.cchouse-migrate`, host: `accounts/<id>/.upgrade/`).
enum UpgradeScripts {
    /// Key in the account's VZMultipleDirectoryShare (hidden: never shown under ~/share).
    static let shareName = ".cchouse-migrate"
    static let archiveName = "claude-home.tgz"
    /// The virtiofs root is mounted at `/mnt/share` on every base (the `~/share` bind is only a view of it).
    static var guestDir: String { FolderPolicy.guestRoot + "/" + shareName }
    /// Backup exit code when the guest has no login state at all (nothing to carry over; not an error).
    static let nothingToKeep = 3
    /// Backup refused: a login entry is a symbolic link / not the expected file type.
    static let unsafeSource = 4
    /// Restore ran, but a credential file is not a readable, non-empty regular file afterwards.
    static let verifyFailed = 5
    /// Restore refused: the archive is missing, a link, or holds anything but plain login-state entries.
    static let unsafeArchive = 6
    /// The files that *are* the Claude Code login; each one in the archive must come back intact.
    static let credentialFiles = [".claude.json", ".claude/.credentials.json"]

    /// Packs `~/.claude.json` and `~/.claude/` without ever following or packing a symbolic link:
    /// the top-level entries and the credential file must be real files / directories (else exit 4),
    /// links inside `~/.claude` are left out, so a dangling or outward link can never stand in for the login.
    static func backup(dir: String = guestDir) -> [String] {
        ["/bin/sh", "-c", """
        set -eu
        umask 077
        cd "$HOME"
        for f in .claude .claude.json .claude/.credentials.json; do
          if [ -L "$f" ]; then exit \(unsafeSource); fi
        done
        if [ -e .claude ] && [ ! -d .claude ]; then exit \(unsafeSource); fi
        if [ -e .claude.json ] && [ ! -f .claude.json ]; then exit \(unsafeSource); fi
        if [ -e .claude/.credentials.json ] && [ ! -f .claude/.credentials.json ]; then exit \(unsafeSource); fi
        L=$(mktemp)
        trap 'rm -f "$L"' EXIT
        if [ -f .claude.json ]; then printf '%s\\0' .claude.json >> "$L"; fi
        if [ -d .claude ]; then find .claude \\( -type f -o -type d \\) -print0 >> "$L"; fi
        [ -s "$L" ] || exit \(nothingToKeep)
        tar -czf "\(dir)/\(archiveName).part" --null --no-recursion -T "$L"
        mv -f "\(dir)/\(archiveName).part" "\(dir)/\(archiveName)"
        sync
        """]
    }

    /// Unpacks only plain `.claude` / `.claude.json` entries (no links, devices, absolute or `..` paths),
    /// then checks every credential file the archive carried is a readable, non-empty regular file.
    static func restore(dir: String = guestDir) -> [String] {
        let checks = credentialFiles.map { f in
            """
            if grep -Fxq -e '\(f)' -e './\(f)' "$L"; then
              if [ -L '\(f)' ] || [ ! -f '\(f)' ] || [ ! -s '\(f)' ] || [ ! -r '\(f)' ]; then exit \(verifyFailed); fi
            fi
            """
        }.joined(separator: "\n")
        return ["/bin/sh", "-c", """
        set -eu
        umask 077
        A="\(dir)/\(archiveName)"
        if [ -L "$A" ] || [ ! -f "$A" ]; then exit \(unsafeArchive); fi
        L=$(mktemp)
        trap 'rm -f "$L"' EXIT
        tar -tzf "$A" > "$L" || exit \(unsafeArchive)
        if grep -Ev '^(\\./)?\\.claude(\\.json|/.*)?$' "$L" | grep -q .; then exit \(unsafeArchive); fi
        if grep -Eq '(^|/)\\.\\.(/|$)' "$L"; then exit \(unsafeArchive); fi
        if tar -tvzf "$A" | grep -q '^[^-d]'; then exit \(unsafeArchive); fi
        tar -xzf "$A" -C "$HOME"
        cd "$HOME"
        \(checks)
        sync
        """]
    }
}

/// What the migration needs from a live account (AccountRuntime; a fake in unit tests).
@MainActor
protocol UpgradeHost: AnyObject {
    var upgradeIsActive: Bool { get }
    var upgradeCanChangeDisks: Bool { get }
    /// Boots the VM if needed and calls back once the guest daemon can be reached (or with an error).
    func upgradeEnsureRunning(_ done: @escaping (Error?) -> Void)
    /// Adds (`dir` non-nil; read-only when `readOnly`) or removes the migration directory from the live share.
    func upgradeAttach(_ dir: URL?, readOnly: Bool)
    /// Runs `cmd` as the guest user; result = exit code.
    func upgradeExec(_ cmd: [String], timeout: TimeInterval, _ done: @escaping (Result<Int, Error>) -> Void)
    /// Stops the VM (graceful, then forced) and calls back when it is down.
    func upgradeStop(_ done: @escaping () -> Void)
    /// The disk under the account changed (new base or rolled back): adopt this config.
    func upgradeAdopt(_ config: AccountConfig)
    /// Rollback failed: the account must not be started again in this session.
    func upgradeBlock(_ reason: String)
}

/// 「升级环境（保留登录态）」: login state out → fresh clone of the new base → login state back in.
/// The old disk is kept until the restore succeeded; any failure after the swap rolls back to it.
@MainActor
final class UpgradeMigration {
    enum Phase: Equatable { case backingUp, cloning, restoring }

    struct Failure: Error, CustomStringConvertible, LocalizedError {
        let description: String
        init(_ d: String) { description = d }
        var errorDescription: String? { description }
    }

    private let store: AccountStore
    private let host: UpgradeHost
    private let id: AccountID
    private let confirmedTarget: AccountStore.UpgradeTarget
    private let owner: AccountTxn.Permit?
    private let stillOwnsAccount: () -> Bool
    private let progress: (Phase) -> Void
    private var completion: ((Result<AccountConfig, Error>) -> Void)?
    private var staging: URL?
    private var mediaTask: Task<Void, Never>?
    private var swapped = false
    private(set) var hadLoginState = false

    init(store: AccountStore, host: UpgradeHost, id: AccountID, confirmedTarget: AccountStore.UpgradeTarget, owner: AccountTxn.Permit? = nil,
         stillOwnsAccount: @escaping () -> Bool = { true }, progress: @escaping (Phase) -> Void = { _ in }) {
        self.store = store; self.host = host; self.id = id; self.confirmedTarget = confirmedTarget
        self.owner = owner
        self.stillOwnsAccount = stillOwnsAccount; self.progress = progress
    }

    private var active: Bool { stillOwnsAccount() && host.upgradeIsActive }

    private func cancelled() {
        finish(.failure(Failure("升级已取消，重启 cchouse 将恢复账号")))
    }

    func run(_ completion: @escaping (Result<AccountConfig, Error>) -> Void) {
        self.completion = completion
        guard active else { return cancelled() }
        do { staging = try store.prepareUpgradeStaging(id, owner: owner) } catch { return finish(.failure(error)) }
        progress(.backingUp)
        host.upgradeEnsureRunning { [weak self] err in
            guard let self else { return }
            guard self.active else { return self.cancelled() }
            if let err { return self.fail("无法启动账号以备份登录态：\(err.localizedDescription)") }
            self.host.upgradeAttach(self.staging, readOnly: false)
            self.host.upgradeExec(UpgradeScripts.backup(), timeout: 600) { [weak self] r in self?.backedUp(r) }
        }
    }

    private func backedUp(_ r: Result<Int, Error>) {
        guard active else { return cancelled() }
        switch r {
        case .failure(let e): return fail("备份登录态失败：\(e.localizedDescription)")
        case .success(UpgradeScripts.nothingToKeep): hadLoginState = false
        case .success(0):
            guard let staging, Self.isUsableArchive(staging.appendingPathComponent(UpgradeScripts.archiveName)) else {
                return fail("备份登录态失败：没有生成备份文件")
            }
            hadLoginState = true
        case .success(UpgradeScripts.unsafeSource):
            return fail("备份登录态失败：~/.claude 或 ~/.claude.json 是符号链接或类型异常，为安全起见不予升级")
        case .success(let code): return fail("备份登录态失败（退出码 \(code)）")
        }
        host.upgradeAttach(nil, readOnly: false)
        progress(.cloning)
        host.upgradeStop { [weak self] in self?.swap() }
    }

    private func swap() {
        guard active else { return cancelled() }
        guard host.upgradeCanChangeDisks else { return fail("账号环境尚未停止，磁盘未更改") }
        guard let owner else {
            do { swappedMedia(try store.beginUpgrade(id, confirmedTarget: confirmedTarget)) }
            catch { failedMediaSwap(error) }
            return
        }
        mediaTask = Task { [weak self] in
            guard let self else { return }
            defer { self.mediaTask = nil }
            do {
                let config = try await self.store.beginUpgradeAwaitingMedia(self.id, confirmedTarget: self.confirmedTarget, owner: owner) {
                    guard self.active, self.host.upgradeCanChangeDisks else { throw RuntimeError("账号环境尚未停止，磁盘未更改") }
                }
                self.swappedMedia(config)
            } catch {
                self.failedMediaSwap(error)
            }
        }
    }

    func cancelMediaVerification() { mediaTask?.cancel() }

    private func failedMediaSwap(_ error: Error) {
        guard active else { return cancelled() }
        if store.upgradeState(id) != nil {
            let reason = "换用新版运行环境失败：\(error)。账号暂不可用。"
            host.upgradeBlock(reason)
            return finish(.failure(Failure(reason)))
        }
        if error is BaseInstaller.InstalledMediaFailure {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            return finish(.failure(error))
        }
        fail("换用新版运行环境失败：\(error)")
    }

    private func swappedMedia(_ config: AccountConfig) {
        swapped = true
        host.upgradeAdopt(config)
        progress(.restoring)
        host.upgradeEnsureRunning { [weak self] err in
            guard let self else { return }
            guard self.active else { return self.cancelled() }
            if let err { return self.fail("新环境启动失败：\(err.localizedDescription)") }
            guard self.hadLoginState else { return self.succeed(config) }
            // The guest only reads the backup now; it must still be the plain file the backup produced.
            guard let staging = self.staging, Self.isUsableArchive(staging.appendingPathComponent(UpgradeScripts.archiveName)) else {
                return self.fail("恢复登录态失败：备份文件已不是普通文件")
            }
            self.host.upgradeAttach(staging, readOnly: true)
            self.host.upgradeExec(UpgradeScripts.restore(), timeout: 600) { [weak self] r in
                guard let self else { return }
                guard self.active else { return self.cancelled() }
                switch r {
                case .success(0):
                    self.host.upgradeAttach(nil, readOnly: false)
                    self.succeed(config)
                case .success(UpgradeScripts.verifyFailed): self.fail("恢复后校验失败：登录凭据文件不是可读的非空普通文件")
                case .success(UpgradeScripts.unsafeArchive): self.fail("恢复登录态失败：备份内容不安全，已拒绝解包")
                case .success(let code): self.fail("恢复登录态失败（退出码 \(code)）")
                case .failure(let e): self.fail("恢复登录态失败：\(e.localizedDescription)")
                }
            }
        }
    }

    /// Only reached after the guest verified the restored credentials (or there were none to restore).
    private func succeed(_ config: AccountConfig) {
        guard active else { return cancelled() }
        do { try store.commitUpgrade(id, owner: owner) } catch {
            NSLog("cchouse: account \(id.rawValue) upgrade commit failed: \(error)")
            if store.upgradeState(id) == .committing {
                // The new disk is verified and kept; only the old copy's delete failed (finished at next launch).
                return finish(.failure(Failure("升级已完成，但删除旧磁盘失败：\(error)。重启 cchouse 会自动完成清理")))
            }
            return fail("提交升级失败：\(error)")
        }
        finish(.success(config))
    }

    /// Before the swap: just clean up. After it: stop, put the old disk back, report.
    private func fail(_ message: String) {
        guard active else { return cancelled() }
        host.upgradeAttach(nil, readOnly: false)
        guard swapped else {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            return finish(.failure(Failure(message + "。账号未作改动。")))
        }
        host.upgradeStop { [weak self] in
            guard let self else { return }
            guard self.active else { return self.cancelled() }
            guard self.host.upgradeCanChangeDisks else {
                return self.finish(.failure(Failure(message + "。重启 cchouse 将继续恢复账号。")))
            }
            do {
                if let restored = try self.store.rollbackUpgrade(self.id, owner: self.owner) { self.host.upgradeAdopt(restored) }
                self.finish(.failure(Failure(message + "。已回滚到升级前的环境。")))
            } catch {
                NSLog("cchouse: account \(self.id.rawValue) upgrade rollback failed: \(error)")
                let reason = message + "。回滚失败：\(error)。\(self.store.upgradeDiskFact(self.id).message)账号已停用。"
                self.host.upgradeBlock(reason)
                self.finish(.failure(Failure(reason)))
            }
        }
    }

    private func finish(_ r: Result<AccountConfig, Error>) {
        let done = completion
        completion = nil
        done?(r)
    }

    /// A regular file (not a symbolic link) starting with the gzip magic 1f 8b.
    nonisolated static func isUsableArchive(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 2 else { return false }
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 2)) == Data([0x1F, 0x8B])
    }
}

/// One-shot guest command over the PTY channel (vsock 1025): OPEN with `cmd`, drain DATA, report EXIT's code.
@MainActor
final class GuestExec {
    private var conn: VZVirtioSocketConnection?
    private var handle: FileHandle?
    private var decoder = PTYFrameDecoder()
    private var done: ((Result<Int, Error>) -> Void)?
    /// Keeps each running exec alive until it reports.
    private static var live: [ObjectIdentifier: GuestExec] = [:]

    static func run(_ vm: VZVirtualMachine, cmd: [String], timeout: TimeInterval, _ done: @escaping (Result<Int, Error>) -> Void) {
        let e = GuestExec()
        e.done = done
        live[ObjectIdentifier(e)] = e
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak e] in e?.end(.failure(UpgradeMigration.Failure("账号环境命令超时"))) }
        Vsock.connectRetrying(vm, port: VsockPort.pty, attempts: 240) { [weak e] r in
            guard let e, e.done != nil else { if case .success(let c) = r { c.close() }; return }
            switch r {
            case .failure(let err): e.end(.failure(err))
            case .success(let c): e.attach(c, cmd: cmd)
            }
        }
    }

    private func attach(_ c: VZVirtioSocketConnection, cmd: [String]) {
        conn = c
        let h = FileHandle(fileDescriptor: c.fileDescriptor, closeOnDealloc: false)
        handle = h
        h.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async { self?.received(data) }
        }
        let frame = PTYFrame.open(cols: 200, rows: 50, cwd: nil, cmd: cmd).encoded()
        let fd = c.fileDescriptor // `c` stays open (self.conn) until end()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = frame.withUnsafeBytes { raw -> Bool in
                var off = 0
                while off < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                    if n <= 0 { if n < 0 && errno == EINTR { continue }; return false }
                    off += n
                }
                return true
            }
            if !ok { DispatchQueue.main.async { self?.end(.failure(UpgradeMigration.Failure("无法向账号环境发送命令"))) } }
        }
    }

    private func received(_ data: Data) {
        guard done != nil else { return }
        if data.isEmpty { return end(.failure(UpgradeMigration.Failure("账号环境命令连接中断"))) }
        do {
            for f in try decoder.feed(data) {
                switch f.kind {
                case .exit: return end(.success(f.exitCode ?? -1))
                case .error: return end(.failure(UpgradeMigration.Failure(f.errorMessage ?? "账号环境命令失败")))
                default: continue // command output is not kept
                }
            }
        } catch {
            end(.failure(error))
        }
    }

    private func end(_ r: Result<Int, Error>) {
        guard let d = done else { return }
        done = nil
        handle?.readabilityHandler = nil
        conn?.close()
        conn = nil
        Self.live[ObjectIdentifier(self)] = nil
        d(r)
    }
}
