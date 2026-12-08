import CCHCore
import Foundation

/// Serializes all hot replacements with the guest's admission lock. A revision describes the
/// desired host mount, while a generation describes one attempt to publish it to one guestd.
@MainActor
final class ShareFenceCoordinator {
    struct Peer: Equatable {
        let bootID: String?
        let capabilities: [String]
        let cgroupReap: Bool
        var supportsFence: Bool { capabilities.contains("share_fence") }
        var supportsSamePath: Bool { capabilities.contains("same_path") }
        var supportsClipboardImage: Bool { capabilities.contains("clipboard_image") }

        init(_ body: GuestChannel.Body) {
            bootID = body["guestd_boot_id"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            capabilities = body["capabilities"]?.strings ?? []
            cgroupReap = body["cgroup_reap"]?.bool == true
        }
    }

    struct Committed: Equatable {
        let bootID: String
        let generation: UInt64
        let names: Set<String>
        let samePathShares: Set<String>
        let samePathErrors: [String: String]

        init(bootID: String, generation: UInt64, names: Set<String>, samePathShares: Set<String> = [],
             samePathErrors: [String: String] = [:]) {
            self.bootID = bootID
            self.generation = generation
            self.names = names
            self.samePathShares = samePathShares
            self.samePathErrors = samePathErrors
        }
    }

    private struct Transaction {
        let bootID: String
        let id = UUID().uuidString
        let generation: UInt64

        func acknowledged(by body: GuestChannel.Body) -> Bool {
            body["ok"]?.bool == true && body["guestd_boot_id"]?.string == bootID &&
                body["tx_id"]?.string == id && body["generation"]?.uint64 == generation
        }
    }

    typealias Send = (GuestProtocol.Request, TimeInterval) async throws -> GuestChannel.Body
    /// If replace is true, replace the VZ share before taking the snapshot from verified fds.
    typealias Mount = (_ replace: Bool) -> [GuestProtocol.ExpectedShare]?

    private let send: Send
    private let mount: Mount
    private let binds: () -> (enabled: Bool, specs: [GuestProtocol.BindSpec])
    private var hadActiveBinds = false
    // An opt-out still owes a detach if the 1024 connection drops before we can send it.
    private var needsBindCleanup = false
    private let onSettled: () -> Void
    private let retryDelay: UInt64
    private var connection = UUID()
    private var work: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var generation: UInt64 = 0
    private var needsReplacement = false
    private var legacyNeedsRefresh = false
    private var canMountBeforePing = true
    private(set) var revision: UInt64 = 0
    private(set) var settledRevision: UInt64?
    private(set) var peer: Peer?
    private(set) var committed: Committed?

    init(retryDelay: UInt64 = 250_000_000, send: @escaping Send, onSettled: @escaping () -> Void = {},
         binds: @escaping () -> (enabled: Bool, specs: [GuestProtocol.BindSpec]) = { (false, []) },
         mount: @escaping Mount) {
        self.retryDelay = retryDelay
        self.send = send
        self.mount = mount
        self.binds = binds
        self.onSettled = onSettled
    }

    func connected(_ newPeer: Peer) {
        guard peer != newPeer else { return }
        disconnected()
        canMountBeforePing = false
        peer = newPeer
        schedule()
        changed()
    }

    /// The socket opened, but its peer's capabilities are still unknown.
    func awaitingPing() {
        disconnected()
        canMountBeforePing = false
    }

    func disconnected() {
        connection = UUID()
        work?.cancel()
        work = nil
        peer = nil
        hadActiveBinds = false
        committed = nil
        settledRevision = nil
        changed()
    }

    func stopped() {
        disconnected()
        needsReplacement = false
        needsBindCleanup = false
        legacyNeedsRefresh = false
        canMountBeforePing = true
    }

    @discardableResult
    func remount(detachSamePath: Bool = false) -> UInt64 {
        revision += 1
        if detachSamePath { needsBindCleanup = true }
        needsReplacement = true
        committed = nil
        settledRevision = nil
        if canMountBeforePing {
            // No control connection has ever opened for this VM. The new guest starts fenced off.
            needsReplacement = mount(true) == nil
            legacyNeedsRefresh = true
        }
        schedule()
        changed()
        return revision
    }

    private func schedule() {
        guard work == nil, let peer else { return }
        let epoch = connection
        work = Task { [weak self] in await self?.reconcile(peer, epoch: epoch) }
    }

    private func reconcile(_ peer: Peer, epoch: UUID) async {
        defer { if connection == epoch { work = nil } }
        while connection == epoch && settledRevision != revision && !Task.isCancelled {
            let target = revision
            do {
                if peer.supportsFence {
                    guard let boot = peer.bootID else { return }
                    generation += 1
                    let tx = Transaction(bootID: boot, generation: generation)
                    let begin = try await send(.shareFenceBegin(guestdBootID: boot, txID: tx.id, generation: tx.generation), 2)
                    guard connection == epoch else { return }
                    guard revision == target else { continue }
                    guard tx.acknowledged(by: begin), let expected = mount(needsReplacement), expected.count <= 256 else {
                        throw RuntimeError("未能确认共享目录")
                    }
                    let commit = try await send(.shareFenceCommit(guestdBootID: boot, txID: tx.id,
                                                                 generation: tx.generation, expectedShares: expected), 3)
                    guard connection == epoch else { return }
                    guard revision == target else { continue }
                    guard tx.acknowledged(by: commit) else { throw RuntimeError("未能确认共享代次") }
                    let names = Set(expected.map(\.shareName))
                    let desired = binds()
                    let specs = desired.specs.filter { names.contains($0.shareName) }
                    var active: Set<String> = []
                    var errors: [String: String] = [:]
                    if peer.supportsSamePath && (desired.enabled || hadActiveBinds || needsBindCleanup) {
                        let outcome = await syncBinds(desired.enabled ? specs : [], transaction: tx)
                        guard connection == epoch else { return }
                        active = outcome.active
                        errors = outcome.errors
                        hadActiveBinds = desired.enabled && !active.isEmpty
                        guard revision == target else { continue }
                        if !desired.enabled {
                            guard outcome.acknowledged else { throw RuntimeError("未能确认已解除同路径挂载") }
                            needsBindCleanup = false
                        }
                    } else if desired.enabled {
                        for spec in specs { errors[spec.shareName] = "账号环境不支持 Mac 同路径映射" }
                    }
                    committed = Committed(bootID: boot, generation: tx.generation, names: names,
                                          samePathShares: active, samePathErrors: errors)
                } else if needsReplacement || legacyNeedsRefresh {
                    if needsReplacement {
                        guard mount(true) != nil else { throw RuntimeError("未能更新共享目录") }
                        needsReplacement = false
                        legacyNeedsRefresh = true
                    }
                    _ = try await send(.dropCaches, 3)
                    guard connection == epoch else { return }
                    guard revision == target else { continue }
                }
                needsReplacement = false
                legacyNeedsRefresh = false
                settledRevision = target
                onSettled()
                changed()
            } catch {
                // A failed or superseded commit can never publish its generation. Retain the
                // remount intent so the next begin can take an inode snapshot before reassigning.
                try? await Task.sleep(nanoseconds: retryDelay)
            }
        }
    }

    private func syncBinds(_ specs: [GuestProtocol.BindSpec], transaction tx: Transaction) async
        -> (active: Set<String>, errors: [String: String], acknowledged: Bool) {
        let request = GuestProtocol.Request.syncBinds(guestdBootID: tx.bootID, txID: tx.id, generation: tx.generation, binds: specs)
        var active: Set<String> = []
        var errors: [String: String] = [:]
        let reply = try? await send(request, 5)
        guard let reply, tx.acknowledged(by: reply), case .array(let entries) = reply["results"] else {
            for spec in specs { errors[spec.shareName] = "账号环境未确认同路径挂载" }
            return (active, errors, false)
        }
        let results = entries.compactMap(GuestProtocol.BindResult.init(wire:))
        let byName = Dictionary(grouping: results, by: \.shareName)
        for spec in specs {
            guard let matches = byName[spec.shareName], matches.count == 1, let result = matches.first,
                  result.hostPath.utf8.elementsEqual(spec.hostPath.utf8) else {
                errors[spec.shareName] = "账号环境未确认同路径挂载"
                continue
            }
            if result.ok { active.insert(spec.shareName) }
            else { errors[spec.shareName] = result.error ?? "账号环境未能挂载同路径" }
        }
        return (active, errors, !specs.isEmpty || entries.isEmpty)
    }

    func wait(timeout: TimeInterval = 5, until ready: @escaping () -> Bool) async -> Bool {
        guard !Task.isCancelled else { return false }
        if ready() { return true }
        let id = UUID()
        let (updates, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listeners[id] = continuation
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            continuation.finish()
        }
        defer {
            listeners.removeValue(forKey: id)
            timer.cancel()
        }
        for await _ in updates {
            if Task.isCancelled { return false }
            if ready() { return true }
        }
        return false
    }

    private func changed() {
        for listener in listeners.values { listener.yield() }
    }
}
