import AppKit
import CCHCore
import Combine
import CryptoKit
import SwiftUI

/// New environment / node flow (the 新建环境 wizard).
/// - 新建: 先用本机网络（create → boot → ready）or 绑定独立网络（edit → dial_ip → 3-step check → create）.
/// - Existing environment: 更换 (fixed_node: replace exit OR swap front relay only), 配置 (offline → hot), 升级 (host_direct → restart + lock).
@MainActor
final class NodeWizard: ObservableObject {
    enum Kind { case new, replace(AccountRuntime) }
    /// What the sheet is doing, from `kind` + the account's network mode.
    enum Flavor { case new, replace, upgrade, configure }
    typealias StepState = NodeCheckState
    enum Phase: Equatable {
        case edit, checking, failed(String), passed, building(Double, String), ready(AccountID)
        case createdIncomplete(String)
    }

    /// The first hop's pinned entry IP (`dial_ip`): resolved once via `cch-nethelper resolve-dial-ip`
    /// (DoH over the physical NIC), then written into the link so runtime needs no host DNS.
    enum Dial: Equatable {
        /// First hop is an IPv4 literal (or already carries `dial_ip`): nothing to resolve.
        case notNeeded
        case resolving(host: String)
        case resolved(host: String, ip: String, source: String)
        case failed(host: String, message: String)

        var host: String? {
            switch self {
            case .notNeeded: return nil
            case .resolving(let h), .resolved(let h, _, _), .failed(let h, _): return h
            }
        }

        func resolvedIP(for host: String?) -> String? {
            guard let host, case .resolved(let resolvedHost, let ip, _) = self, resolvedHost == host else { return nil }
            return ip
        }

        func isReady(for firstHop: NodeSpec?) -> Bool {
            guard let firstHop else { return false }
            guard let host = Self.unpinnedDomain(firstHop) else { return true }
            return resolvedIP(for: host) != nil
        }

        static func unpinnedDomain(_ node: NodeSpec) -> String? {
            guard node.dialIP == nil, !IPv4.isLiteral(node.host), !node.host.contains(":") else { return nil }
            return node.host
        }
    }

    let kind: Kind
    let flavor: Flavor
    /// True when replacing an already-bound `fixed_node` environment whose SecretStore has a readable exit URI.
    let canSwapRelayOnly: Bool
    /// True when the existing bound secret already had a front relay hop configured.
    let hadExistingFront: Bool
    unowned let model: AppModel
    @Published var name: String
    @Published var exit: String
    @Published var relayExpanded = false
    @Published var replacePath: NodeReplacePath = .replaceExit {
        didSet {
            if replacePath == .swapRelay, !canSwapRelayOnly {
                replacePath = .replaceExit
                return
            }
            if replacePath != oldValue {
                clearFrontRelay = false
                pendingSwapResolvedExitDialIP = nil
                swapCheckedExitDigest = nil
                if replacePath == .swapRelay {
                    relayExpanded = true
                }
                refreshDial()
            }
        }
    }
    @Published var clearFrontRelay = false {
        didSet {
            if clearFrontRelay {
                if !front.isEmpty { front = "" }
                selectedRelayPresetID = nil
                selectedPresetURI = nil
                saveRelayAsPreset = false
                newRelayPresetName = ""
                refreshDial()
            }
        }
    }
    @Published var selectedRelayPresetID: UUID? = nil
    @Published var saveRelayAsPreset = false {
        didSet {
            if !saveRelayAsPreset {
                newRelayPresetName = ""
            }
        }
    }
    @Published var newRelayPresetName = ""
    @Published var front = "" {
        didSet {
            let trimmed = front.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if selectedRelayPresetID != nil {
                    selectedRelayPresetID = nil
                    selectedPresetURI = nil
                }
                if !relayExpanded { relayExpanded = true }
                if clearFrontRelay { clearFrontRelay = false }
            } else if selectedRelayPresetID == nil {
                saveRelayAsPreset = false
            }
        }
    }
    /// 新建 only: which kind of environment to create.
    @Published var netMode: NetworkMode = .fixedNode
    @Published var phase: Phase = .edit
    @Published var steps: [StepState] = [.waiting, .waiting, .waiting]
    @Published private(set) var dial: Dial = .notNeeded
    @Published private(set) var buildingName: String?
    private var result: ProxyProbe.Result?
    private var selectedPresetURI: String?
    /// SHA-256 digest of the existing exit URI verified during `.swapRelay` check (never holds plaintext URI).
    private var swapCheckedExitDigest: String?
    /// Resolved `dial_ip` when clearing front relay on an unpinned-domain preserved exit.
    private var pendingSwapResolvedExitDialIP: String?
    private var bag: Set<AnyCancellable> = []
    private var resolveGen = 0
    private var checkTask: Task<Void, Never>?
    private var checkGeneration = 0
    /// Injectable resolver for tests; production calls `cch-nethelper resolve-dial-ip`.
    var resolveDialIP: @Sendable (String) throws -> DialIP.Resolved = { host in
        try DialIP.resolve(host: host, helper: Helpers.nethelper)
    }
    /// Injectable probe runner for tests; production runs `NodeProbeRunner`.
    var runProbe: @Sendable (ProxySecret, URL, @escaping @MainActor (NodeCheckStep, NodeCheckState) -> Void) async throws -> ProxyProbe.Result = { secret, runDir, onStep in
        try await NodeProbeRunner(pidfileOwner: "wizard").run(secret: secret, runDir: runDir, onStep: onStep)
    }

    init(model: AppModel, kind: Kind, prefill: String?, result: ProxyProbe.Result? = nil) {
        self.model = model
        self.kind = kind
        self.result = result
        let resolvedFlavor: Flavor
        switch kind {
        case .new: resolvedFlavor = .new
        case .replace(let rt): resolvedFlavor = Self.flavor(for: rt.mode, needsBinding: Self.needsBinding(rt))
        }
        self.flavor = resolvedFlavor
        // P2-1: Determine swap-relay availability strictly from non-secret config metadata;
        // existing SecretStore credentials are loaded on demand only at check/apply time.
        if case .replace(let rt) = kind, resolvedFlavor == .replace,
           let proxy = rt.config.proxy, !proxy.isPendingBinding {
            self.canSwapRelayOnly = true
            self.hadExistingFront = proxy.mode == "two_hop"
        } else {
            self.canSwapRelayOnly = false
            self.hadExistingFront = false
        }
        self.exit = prefill ?? ""
        self.name = ""
        if case .replace(let rt) = kind {
            rt.$vmState.combineLatest(rt.$bootedMode).dropFirst()
                .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
        model.$flaggedExitRecords.dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        model.$relayPresetSummaries.dropFirst()
            .sink { [weak self] summaries in
                guard let self else { return }
                if let id = self.selectedRelayPresetID, !summaries.contains(where: { $0.id == id }) {
                    self.clearDeletedSelectedPreset()
                }
                self.objectWillChange.send()
            }
            .store(in: &bag)
        if prefill != nil { netMode = .fixedNode }
        Publishers.CombineLatest($exit, $front)
            .debounce(for: .milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDial() }
            .store(in: &bag)
    }

    /// The wizard an existing account's 网络 card opens (docs/ux/matrix/overview-actions.md).
    static func flavor(for mode: NetworkMode, needsBinding: Bool) -> Flavor {
        switch mode {
        case .fixedNode: return needsBinding ? .configure : .replace
        case .offline: return .configure
        case .hostDirect: return .upgrade
        }
    }

    static func needsBinding(_ rt: AccountRuntime) -> Bool {
        rt.mode == .fixedNode && (rt.config.proxy == nil || rt.config.proxy?.isPendingBinding == true)
    }

    var isReplace: Bool { if case .replace = kind { return true }; return false }
    var isSwapRelayOnly: Bool { flavor == .replace && canSwapRelayOnly && replacePath == .swapRelay }
    private var targetName: String { if case .replace(let rt) = kind { return rt.config.displayName }; return "" }

    /// Previous exit IP of the environment being replaced (for swap-relay drift verification).
    var previousExitIP: String? {
        guard case .replace(let rt) = kind else { return nil }
        let raw = (rt.displayedProbe?.ip ?? rt.config.lastProbe?.ip)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Non-secret summary card label for the preserved exit in `.swapRelay` mode.
    var preservedExitSummary: String {
        guard case .replace(let rt) = kind else { return "" }
        if let probe = rt.displayedProbe {
            let loc = probe.location.trimmingCharacters(in: .whitespacesAndNewlines)
            if !loc.isEmpty {
                return "当前出口：\(probe.ip) · \(loc)（保持不变）"
            }
            return "当前出口：\(probe.ip)（保持不变）"
        }
        if let label = rt.config.proxy?.endpointLabel, !label.isEmpty {
            return "当前出口：\(label)（保持不变）"
        }
        return "当前出口（保持不变）"
    }

    var canApplyNodeBinding: Bool {
        guard case .replace(let rt) = kind else { return true }
        return rt.canApplyNodeBinding
    }

    private var willRestart: Bool {
        guard flavor == .upgrade, case .replace(let rt) = kind else { return false }
        return rt.willRestartWhenApplyingNode
    }

    var exitRisks: [ExitRiskAdvisory] {
        guard phase == .passed, let result else { return [] }
        return ExitRiskAdvisor.evaluate(probe: result, flaggedRecord: model.flaggedExitRecord(for: result.ip))
    }

    /// Title, warning and ready-page buttons: the same derivation docs/ux/matrix/node-sheet.md is generated from.
    var spec: NodeSheetSpec {
        NodeSheetSpec.derive(NodeSheetSnapshot(
            flavor: flavor,
            netMode: netMode,
            phase: phase,
            willRestart: willRestart,
            duplicateName: duplicateOf?.config.displayName,
            hasExitText: !trimmedExit.isEmpty,
            latencyMs: result?.latencyMs,
            exitRisks: exitRisks,
            replacePath: replacePath,
            canSwapRelay: canSwapRelayOnly,
            previousExitIP: previousExitIP,
            probedExitIP: result?.ip
        ))
    }
    var title: String { spec.title }

    var targetDisplayName: String { targetName }

    /// Footer 「已锁定入口 IP」: the first hop is pinned to a resolved / given `dial_ip`.
    var lockedEntry: Bool {
        firstHop?.dialIP != nil || dial.resolvedIP(for: firstHopDomain) != nil
    }

    /// 新建 with 本机网络: no node at all.
    var createsWithoutNode: Bool { flavor == .new && netMode != .fixedNode }

    /// What the account is called in the app: the name as typed (any language), or 「环境 N」.
    var displayName: String { Self.displayName(typed: name, existing: model.runtimes.map(\.config.displayName)) }

    /// The account's ID (directory name, `cch <id>`), derived from the display name — never typed.
    var accountID: AccountID? {
        guard !isReplace else { return nil }
        return AccountID.make(forDisplayName: displayName, taken: model.store.takenAccountIDs)
    }

    nonisolated static func displayName(typed: String, existing: [String]) -> String {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        var n = existing.count + 1
        while existing.contains("环境 \(n)") { n += 1 }
        return "环境 \(n)"
    }

    /// Shown as soon as the name is typed (not only after pressing 创建).
    nonisolated static func nameError(typed: String, existing: [String]) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 40 { return "名称最多 40 个字" }
        if !t.isEmpty, existing.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) { return "已有同名环境「\(t)」，换一个名称吧" }
        return nil
    }

    var nameError: String? {
        guard !isReplace else { return nil }
        return Self.nameError(typed: name, existing: model.runtimes.map(\.config.displayName))
    }

    var relayPresetNameError: String? {
        guard saveRelayAsPreset, usesRelay, selectedRelayPresetID == nil, !clearFrontRelay else { return nil }
        let trimmed = newRelayPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > RelayPresetStore.maxNameLength {
            return "预设名称最多 \(RelayPresetStore.maxNameLength) 个字"
        }
        return nil
    }

    var suggestedRelayPresetName: String {
        if case .valid(let spec) = frontClassification {
            return RelayPresetStore.suggestedName(
                for: spec,
                existingNames: model.relayPresetSummaries.map(\.name)
            )
        }
        return "常用中转"
    }

    var selectedRelayPreset: RelayPresetSummary? {
        guard let id = selectedRelayPresetID else { return nil }
        return model.relayPresetSummaries.first(where: { $0.id == id })
    }

    /// The active front relay URI (from either a selected saved preset or custom text input).
    /// Private so UI views never accidentally display raw preset credentials in text fields.
    private var activeFrontURI: String? {
        guard !clearFrontRelay else { return nil }
        if selectedRelayPresetID != nil {
            let trimmed = selectedPresetURI?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        let trimmed = trimmedFront
        return trimmed.isEmpty ? nil : trimmed
    }

    var usesRelay: Bool { activeFrontURI != nil }
    var exitClassification: NodeInput.Classification { NodeInput.classify(exit) }
    var frontClassification: NodeInput.Classification {
        activeFrontURI.map(NodeInput.classify) ?? .empty
    }

    var frontNeedsAttention: Bool {
        guard usesRelay, !clearFrontRelay else { return false }
        if frontClassification.blockingMessage != nil { return true }
        if case .failed(let host, _) = dial, host == firstHopDomain { return true }
        return false
    }

    var isRelayVisible: Bool { isSwapRelayOnly || relayExpanded || frontNeedsAttention }

    var validationError: String? {
        if let e = nameError { return e }
        if let e = relayPresetNameError { return e }
        if isSwapRelayOnly {
            if clearFrontRelay { return nil }
            if let e = frontClassification.blockingMessage { return "中转网络：\(e)" }
            if case .failed(let host, _) = dial, host == firstHopDomain { return "找不到服务器 \(host)" }
            return nil
        }
        if let e = exitClassification.blockingMessage { return e }
        if usesRelay, let e = frontClassification.blockingMessage { return "中转网络：\(e)" }
        if case .failed(let host, _) = dial, host == firstHopDomain { return "找不到服务器 \(host)" }
        return nil
    }

    /// The check may only run once a domain first hop has its `dial_ip`.
    var dialReady: Bool {
        if isSwapRelayOnly && clearFrontRelay { return true }
        return dial.isReady(for: firstHop)
    }

    /// Whether the user can start checking immediately from the edit form (unresolved domains are
    /// resolved inline during Step 1 instead of silently disabling the 检测 button).
    var canRunCheck: Bool {
        guard phase == .edit, validationError == nil else { return false }
        if isSwapRelayOnly {
            return clearFrontRelay ? hadExistingFront : firstHop != nil
        }
        return firstHop != nil && (isReplace || model.canCreateAccount)
    }

    /// Another environment already exits via this IP (literal host now, probed IP after checking).
    var duplicateOf: AccountRuntime? {
        let ip: String?
        if isSwapRelayOnly {
            ip = result?.ip
        } else {
            ip = result?.ip ?? (try? NodeURI.parse(exit).get())?.ipv4Host
        }
        guard let ip else { return nil }
        let me: AccountID? = { if case .replace(let rt) = kind { return rt.id }; return nil }()
        return AccountBackupCoordinator.duplicateExitIP(ip, in: model.runtimes, excluding: me)
    }

    private var trimmedExit: String { exit.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedFront: String { front.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Selects a saved relay preset without placing raw credentials into the plaintext text field.
    /// Passing `nil` switches back to custom input and clears any draft front URI.
    func selectRelayPreset(_ id: UUID?) {
        guard let id else {
            selectedRelayPresetID = nil
            selectedPresetURI = nil
            front = ""
            saveRelayAsPreset = false
            newRelayPresetName = ""
            refreshDial()
            return
        }
        do {
            guard model.relayPresetSummaries.contains(where: { $0.id == id }),
                  let uri = try model.relayPresetURI(for: id) else {
                clearDeletedSelectedPreset()
                return
            }
            clearFrontRelay = false
            selectedRelayPresetID = id
            selectedPresetURI = uri
            front = ""
            saveRelayAsPreset = false
            newRelayPresetName = ""
            relayExpanded = true
            refreshDial()
        } catch {
            clearDeletedSelectedPreset()
        }
    }

    private func clearDeletedSelectedPreset() {
        selectedRelayPresetID = nil
        selectedPresetURI = nil
        front = ""
        saveRelayAsPreset = false
        newRelayPresetName = ""
        if phase == .passed || phase == .checking {
            returnToEdit()
        } else {
            refreshDial()
        }
    }

    /// Re-verifies that a selected preset still exists before committing; invalidates to `.edit` if removed.
    private func ensureSelectedPresetStillExists() -> Bool {
        guard let id = selectedRelayPresetID else { return true }
        let exists = model.relayPresetSummaries.contains(where: { $0.id == id })
            && ((try? model.relayPresetURI(for: id)) != nil)
        if !exists {
            clearDeletedSelectedPreset()
            return false
        }
        return true
    }

    /// The secret as it will be stored in non-swapRelay mode: the first hop carries the resolved `dial_ip`.
    var secret: ProxySecret {
        var exitLink = trimmedExit
        var frontLink: String? = activeFrontURI
        if let ip = dial.resolvedIP(for: firstHopDomain) {
            if let f = frontLink { frontLink = NodeURI.withDialIP(f, ip: ip) } else { exitLink = NodeURI.withDialIP(exitLink, ip: ip) }
        }
        return ProxySecret(exit: exitLink, front: frontLink)
    }

    private var firstHop: NodeSpec? {
        if isSwapRelayOnly {
            guard !clearFrontRelay, let raw = activeFrontURI else { return nil }
            if case .valid(let spec) = NodeInput.classify(raw) { return spec }
            return nil
        }
        let raw = activeFrontURI ?? trimmedExit
        if case .valid(let spec) = NodeInput.classify(raw) { return spec }
        return nil
    }

    /// Host of the first hop when it is a domain without a pinned `dial_ip`.
    private var firstHopDomain: String? {
        firstHop.flatMap(Dial.unpinnedDomain)
    }

    /// Re-resolves when the first hop's domain changed (debounced from the link fields).
    func refreshDial() {
        guard phase == .edit else { return }
        guard let host = firstHopDomain else { resolveGen += 1; dial = .notNeeded; return }
        if dial.host == host, case .resolved = dial { return }
        if dial.host == host, case .resolving = dial { return }
        resolveGen += 1
        let gen = resolveGen
        dial = .resolving(host: host)
        let resolver = resolveDialIP
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = Result { try resolver(host) }
            DispatchQueue.main.async {
                guard let self, self.resolveGen == gen else { return }
                guard self.firstHopDomain == host else { self.dial = .notNeeded; return }
                switch r {
                case .success(let v): self.dial = .resolved(host: host, ip: v.ip, source: v.source)
                case .failure(let e): self.dial = .failed(host: host, message: "\(e)")
                }
            }
        }
    }

    func retryDial() { resolveGen += 1; dial = .notNeeded; refreshDial() }

    func runCheck() {
        guard canRunCheck else { return }
        let swapMode = isSwapRelayOnly
        let clearingFront = swapMode && clearFrontRelay
        let preservedExistingExit: String?
        let preservedExitSpec: NodeSpec?
        if swapMode {
            guard case .replace(let rt) = kind,
                  let existing = try? model.store.secrets.load(rt.config.id),
                  case .success(let parsedExit) = NodeURI.parseStored(existing.exit) else {
                steps = NodeCheckReport.states([.waiting, .waiting, .waiting], failedAt: .connectivity, label: "原出口配置不可读")
                phase = .failed("无法读取当前出口配置，请改用「更换出口网络」。")
                return
            }
            preservedExistingExit = existing.exit
            preservedExitSpec = parsedExit
            swapCheckedExitDigest = Self.sha256Hex(existing.exit)
            pendingSwapResolvedExitDialIP = nil
        } else {
            preservedExistingExit = nil
            preservedExitSpec = nil
            swapCheckedExitDigest = nil
            pendingSwapResolvedExitDialIP = nil
        }

        let unresolvedHost: String?
        if clearingFront {
            unresolvedHost = preservedExitSpec.flatMap(Dial.unpinnedDomain)
        } else if let host = firstHopDomain, !dialReady {
            unresolvedHost = host
        } else {
            unresolvedHost = nil
        }
        if unresolvedHost != nil { resolveGen += 1 }
        phase = .checking
        steps = [.running, .waiting, .waiting]
        result = nil
        let runDir = model.store.paths.runDir
        let resolver = resolveDialIP
        let probeExecutor = runProbe
        checkGeneration += 1
        let generation = checkGeneration
        checkTask = Task(priority: .userInitiated) { [weak self] in
            defer { if self?.checkGeneration == generation { self?.checkTask = nil } }
            guard let self else { return }
            if let host = unresolvedHost {
                let resolved = await Task.detached(priority: .userInitiated) {
                    Result { try resolver(host) }
                }.value
                guard self.checkGeneration == generation, !Task.isCancelled else { return }
                switch resolved {
                case .success(let v):
                    if clearingFront {
                        self.pendingSwapResolvedExitDialIP = v.ip
                    } else {
                        self.dial = .resolved(host: host, ip: v.ip, source: v.source)
                    }
                case .failure(let error):
                    if !clearingFront {
                        self.dial = .failed(host: host, message: "\(error)")
                    }
                    self.steps = NodeCheckReport.states(self.steps, failedAt: .connectivity, label: "找不到服务器")
                    self.phase = .failed("找不到服务器 \(host)")
                    return
                }
            }
            let secret: ProxySecret
            if swapMode, let existingExit = preservedExistingExit {
                if clearingFront {
                    let finalExit = self.pendingSwapResolvedExitDialIP.map { NodeURI.withDialIP(existingExit, ip: $0) } ?? existingExit
                    secret = ProxySecret(exit: finalExit, front: nil)
                } else {
                    guard let activeFront = self.activeFrontURI else {
                        self.phase = .failed("请先选择或输入前置中转链接")
                        return
                    }
                    let frontLink = self.dial.resolvedIP(for: self.firstHopDomain)
                        .map { NodeURI.withDialIP(activeFront, ip: $0) } ?? activeFront
                    secret = ProxySecret(exit: existingExit, front: frontLink)
                }
            } else {
                secret = self.secret
            }
            do {
                let result = try await probeExecutor(secret, runDir) { [weak self] step, state in
                    guard let self, self.checkGeneration == generation else { return }
                    self.steps[step.rawValue] = state
                }
                guard self.checkGeneration == generation else { return }
                self.result = result
                self.phase = .passed
            } catch {
                guard self.checkGeneration == generation else { return }
                if let failure = error as? NodeProbeRunner.Failure {
                    self.steps = NodeCheckReport.states(self.steps, failedAt: failure.step, label: failure.label)
                }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelCheck() {
        checkGeneration += 1
        checkTask?.cancel()
        checkTask = nil
    }

    func returnToEdit() {
        cancelCheck()
        result = nil
        swapCheckedExitDigest = nil
        pendingSwapResolvedExitDialIP = nil
        phase = .edit
        refreshDial()
    }

    /// 先用本机网络: no node, no secret; boots right away, then the same 「已就绪」 page as a fixed node.
    func createWithoutNode() {
        guard createsWithoutNode, nameError == nil, let id = accountID, model.canCreateAccount else { return }
        create(id: id, network: netMode, node: nil, secret: nil, probe: nil)
    }

    func apply() {
        guard phase == .passed, dialReady, canApplyNodeBinding else { return }
        guard ensureSelectedPresetStillExists() else { return }
        if isSwapRelayOnly {
            applySwapRelayOnly()
            return
        }
        let secret = self.secret
        guard let node = try? NodeURI.parse(secret.exit).get() else { return }
        switch kind {
        case .replace(let rt):
            let restarts = rt.willRestartWhenApplyingNode
            let replacing = flavor == .replace
            do {
                try rt.applyNewNode(secret: secret, node: node, probe: result) { [weak model] r in
                    Self.reportNodeRestart(r, replacing: replacing, model: model)
                }
                let presetError = persistRelayPresetIfRequested()
                model.sheet = nil
                if let presetError {
                    model.showToast("网络已更新，但保存常用前置中转失败：\(presetError)", duration: 6)
                } else if !restarts {
                    // A restart reports its outcome after the binding and guest startup settle.
                    model.showToast(replacing ? "已更换网络" : "已绑定网络")
                }
            } catch {
                phase = .failed("保存失败：\(AccountErrorPresentation.message(error))")
            }
        case .new:
            guard let id = accountID, nameError == nil, model.canCreateAccount else { return }
            let probe = result.map {
                AccountConfig.Probe(ip: $0.ip, location: $0.location, isp: $0.isp, latencyMs: $0.latencyMs,
                                    checkedAt: Date(), timezone: $0.timezone)
            }
            create(id: id, network: .fixedNode, node: node, secret: secret, probe: probe)
        }
    }

    private func applySwapRelayOnly() {
        guard case .replace(let rt) = kind else { return }
        let existingSecret: ProxySecret
        do {
            guard let loaded = try model.store.secrets.load(rt.config.id) else {
                phase = .failed("保存失败：无法读取当前出口配置，请改用「更换出口网络」。")
                return
            }
            existingSecret = loaded
        } catch {
            phase = .failed("保存失败：\(AccountErrorPresentation.message(error))")
            return
        }
        if let expectedDigest = swapCheckedExitDigest, Self.sha256Hex(existingSecret.exit) != expectedDigest {
            phase = .failed("原出口配置已变更，请重新检测后再保存。")
            return
        }
        let finalSecret: ProxySecret
        if clearFrontRelay {
            let finalExit = pendingSwapResolvedExitDialIP
                .map { NodeURI.withDialIP(existingSecret.exit, ip: $0) } ?? existingSecret.exit
            finalSecret = ProxySecret(exit: finalExit, front: nil)
        } else {
            guard let activeFront = activeFrontURI else { return }
            let finalFront = dial.resolvedIP(for: firstHopDomain)
                .map { NodeURI.withDialIP(activeFront, ip: $0) } ?? activeFront
            finalSecret = ProxySecret(exit: existingSecret.exit, front: finalFront)
        }
        guard let exitNode = try? NodeURI.parseStored(finalSecret.exit).get() else {
            phase = .failed("保存失败：原出口配置格式无效，请改用「更换出口网络」。")
            return
        }
        let restarts = rt.willRestartWhenApplyingNode
        let cleared = clearFrontRelay
        do {
            try rt.applyNewNode(secret: finalSecret, node: exitNode, probe: result) { [weak model] r in
                Self.reportNodeRestart(r, replacing: true, model: model)
            }
            let presetError = persistRelayPresetIfRequested()
            model.sheet = nil
            if let presetError {
                model.showToast("网络已更新，但保存常用前置中转失败：\(presetError)", duration: 6)
            } else if !restarts {
                model.showToast(cleared ? "已移除前置中转" : "已更换前置中转")
            }
        } catch {
            phase = .failed("保存失败：\(AccountErrorPresentation.message(error))")
        }
    }

    private func persistRelayPresetIfRequested() -> String? {
        guard saveRelayAsPreset, usesRelay, selectedRelayPresetID == nil, !clearFrontRelay else { return nil }
        let typed = newRelayPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        let presetName = typed.isEmpty ? suggestedRelayPresetName : typed
        do {
            _ = try model.saveRelayPreset(name: presetName, uri: trimmedFront)
            return nil
        } catch {
            NSLog("cchouse: failed to save relay preset after node apply")
            return AccountErrorPresentation.message(error)
        }
    }

    private static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static let buildingCreateStage = "正在创建环境…"
    static let buildingStartStage = "正在启动环境…"

    var canRetryFromFailed: Bool {
        guard case .failed = phase else { return false }
        if createsWithoutNode {
            return nameError == nil && accountID != nil && model.canCreateAccount
        }
        if isSwapRelayOnly {
            return relayPresetNameError == nil
                && (clearFrontRelay ? hadExistingFront : (frontClassification.blockingMessage == nil && firstHop != nil))
        }
        return nameError == nil && relayPresetNameError == nil
            && exitClassification.blockingMessage == nil
            && (!usesRelay || frontClassification.blockingMessage == nil)
            && firstHop != nil && (isReplace || model.canCreateAccount)
    }

    func retryFailed() {
        guard canRetryFromFailed else { return }
        if createsWithoutNode {
            phase = .edit
            createWithoutNode()
            return
        }
        if case .failed = dial {
            resolveGen += 1
            dial = .notNeeded
        }
        phase = .edit
        runCheck()
    }

    private func create(id: AccountID, network: NetworkMode, node: NodeSpec?,
                        secret: ProxySecret?, probe: AccountConfig.Probe?) {
        if case .building = phase { return }
        let display = displayName
        let store = model.store
        buildingName = display
        phase = .building(0.35, Self.buildingCreateStage)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try store.create(id: id, displayName: display,
                                          network: network, node: node, secret: secret, probe: probe) }
            }.value
            guard !model.isQuitting else { return }
            switch result {
            case .failure(let error): phase = .failed(AccountErrorPresentation.message(error))
            case .success(let config):
                if network == .fixedNode, let presetError = self.persistRelayPresetIfRequested() {
                    model.showToast("环境已创建，但保存常用前置中转失败：\(presetError)", duration: 6)
                }
                let rt = model.added(config)
                model.tab = .overview
                phase = .building(0.72, Self.buildingStartStage)
                rt.start { [self] result in
                    switch result {
                    case .success: self.phase = .ready(id)
                    case .failure(let error): self.phase = .createdIncomplete("已创建，但启动失败：\(AccountErrorPresentation.message(error))")
                    }
                }
            }
        }
    }

    static func reportNodeRestart(_ result: Result<Void, Error>, replacing: Bool, model: AppModel?) {
        let operation = replacing ? "更换网络" : "绑定网络"
        switch result {
        case .success: model?.showToast("已\(operation)")
        case .failure(is AccountRuntime.GuestStartupTimeout):
            break // The workspace already shows the persistent startup error.
        case .failure(let error as AccountRuntime.BoundNodeStartupError):
            model?.dialog = .error(error.description)
        case .failure(let error): model?.dialog = .error("\(operation)失败：\(AccountErrorPresentation.message(error))")
        }
    }
}

struct NodeSheet: View {
    @StateObject var wizard: NodeWizard

    var body: some View {
        let page = NodeSheetPage(wizard: wizard)
        let footer = page.footer()
        CCSheet(wizard.title, closeDisabled: page.isBuilding, closeBindsEscape: !footer.bindsEscape,
                dismissDisabled: page.isBuilding, onClose: { wizard.model.sheet = nil }) {
            page.content
        } footer: {
            footer
        }
        .onChange(of: page.isBuilding, initial: true) { wizard.model.sheetDismissDisabled = page.isBuilding }
        .onDisappear { wizard.cancelCheck() }
    }
}

@MainActor
struct NodeSheetPage {
    @ObservedObject var wizard: NodeWizard
    var afterDismiss: Binding<(() -> Void)?> = .constant(nil)
    var pickFolder: @MainActor (AppModel, AccountRuntime) -> Void = { $0.pickFolder(for: $1) }
    private var model: AppModel { wizard.model }

    var isBuilding: Bool { if case .building = wizard.phase { return true }; return false }

    @ViewBuilder var content: some View {
        switch wizard.phase {
        case .edit:
            if wizard.flavor == .new {
                VStack(alignment: .leading, spacing: 8) {
                    ModeTabs(selection: $wizard.netMode)
                    if let desc = wizard.spec.modeDescription {
                        Text(desc)
                            .font(.cc(.footnote))
                            .foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                CCFormField("名称") {
                    CCTextField(text: $wizard.name,
                                placeholder: NodeWizard.displayName(typed: "", existing: model.runtimes.map(\.config.displayName)),
                                error: wizard.nameError)
                }
            }
            if !wizard.createsWithoutNode {
                nodeFields
            }
        case .checking, .failed, .passed:
            if wizard.createsWithoutNode, case .failed(let msg) = wizard.phase {
                ErrorNote(text: msg)
            } else {
                checkRows
            }
        case .createdIncomplete(let message):
            ErrorNote(text: message)
        case .building(let p, let stage):
            VStack(alignment: .leading, spacing: 4) {
                Text("正在创建「\(wizard.buildingName ?? wizard.displayName)」").bold().foregroundStyle(Palette.ink)
                if !stage.isEmpty {
                    Text(stage)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.ink2)
                }
            }
            WizardProgressBar(value: p)
        case .ready(let id):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.cc(.status)).foregroundStyle(Palette.green)
                Text("\(model.runtime(id)?.config.displayName ?? id.rawValue) 已就绪").bold().foregroundStyle(Palette.ink)
                Spacer()
            }
        }
    }

    @ViewBuilder private var nodeFields: some View {
        if wizard.spec.showReplacePathPicker == true {
            ReplacePathTabs(selection: $wizard.replacePath)
        }
        if wizard.isSwapRelayOnly {
            swapRelayFields
        } else {
            fullNodeFields
        }
        if let inline = inlineValidationNotice {
            Text(inline.text)
                .font(.cc(.footnote))
                .foregroundStyle(inline.tone == .warning ? Palette.amber : Palette.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var swapRelayFields: some View {
        PreservedExitCard(summary: wizard.preservedExitSummary, hadExistingFront: wizard.hadExistingFront)
        if !wizard.clearFrontRelay {
            relayInputControls(fieldLabel: "中转网络", collapseOnClear: false)
            DialIPBox(dial: wizard.dial, retry: { wizard.retryDial() })
        } else {
            Text("将移除当前前置中转，保留原出口配置并直接连接（检测时会核对实际出口 IP）。")
                .font(.cc(.footnote))
                .foregroundStyle(Palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        if wizard.hadExistingFront {
            Toggle("移除前置中转，改为直连出口", isOn: $wizard.clearFrontRelay)
                .toggleStyle(.checkbox)
                .font(.cc(.footnote))
                .foregroundStyle(Palette.ink2)
        }
        Text(wizard.clearFrontRelay ? "本机 → 出口（直连）" : "本机 → 中转 → 出口（最终 IP）")
            .font(.cc(.footnote))
            .foregroundStyle(Palette.ink2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var fullNodeFields: some View {
        // The only two warnings the form keeps: binding locks the environment to the network (and restarts it),
        // and a different region can trip risk control on a logged-in Claude account.
        if let warning = wizard.spec.warning {
            NoteBox(tone: .amber, text: warning)
        }
        CCFormField("网络地址") {
            CCTextField(text: $wizard.exit, placeholder: "粘贴网络链接，或 IP:端口:用户名:密码", style: .mono,
                        dot: dotColor(for: wizard.exitClassification))
        } trailing: {
            if let title = wizard.spec.getNodeLinkTitle {
                Button {
                    NSWorkspace.shared.open(NodeSheetSpec.networkGuideURL)
                } label: {
                    HStack(spacing: 3) {
                        Text(title)
                        Image(systemName: "arrow.up.right")
                            .font(.cc(.inline, weight: .semibold))
                    }
                }
                .buttonStyle(.ccLink)
                .help("在浏览器中打开 cchouse.app/docs/network")
                .accessibilityLabel(title)
            } else {
                // Keep the label row height steady (matching CCLinkButtonStyle's 22pt minHeight) so typing does not shift the sheet.
                Color.clear.frame(width: 0, height: 22)
            }
        }
        if case .convert(let conversion) = wizard.exitClassification {
            ProxyConversionBox(conversion: conversion) { wizard.exit = $0 }
        }
        DialIPBox(dial: wizard.dial, retry: { wizard.retryDial() })
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        wizard.relayExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: wizard.isRelayVisible ? "chevron.down" : "chevron.right")
                            .font(.cc(.inline, weight: .semibold))
                        Text(wizard.frontNeedsAttention
                             ? "通过前置中转连接（需修正）"
                             : (wizard.usesRelay && !wizard.isRelayVisible ? "通过前置中转连接（已启用）" : "通过前置中转连接（可选）"))
                    }
                }
                .buttonStyle(.ccLink)
                .padding(.leading, -5)
                .disabled(wizard.frontNeedsAttention)
                .help(wizard.frontNeedsAttention ? "请先修正或清空中转网络" : "")
                Spacer(minLength: 4)
                if !wizard.isRelayVisible, !model.relayPresetSummaries.isEmpty {
                    CCActionMenu("选用预设", accessibilityLabel: "选用常用前置中转预设") {
                        ForEach(model.relayPresetSummaries) { preset in
                            Button(preset.pickerLabel) {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    wizard.selectRelayPreset(preset.id)
                                }
                            }
                        }
                    }
                }
            }
            if wizard.isRelayVisible {
                relayInputControls(fieldLabel: "中转网络", collapseOnClear: true)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                Text("本机 → 中转 → 出口（最终 IP）")
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if let note = wizard.spec.duplicateNote { NoteBox(tone: .amber, text: note) }
    }

    @ViewBuilder
    private func relayInputControls(fieldLabel: String, collapseOnClear: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.relayPresetSummaries.isEmpty {
                HStack(spacing: 8) {
                    Text("常用前置中转")
                        .font(.cc(.footnote, weight: .medium))
                        .foregroundStyle(Palette.ink2)
                    Spacer(minLength: 4)
                    Picker("常用前置中转", selection: Binding(
                        get: { wizard.selectedRelayPresetID },
                        set: { wizard.selectRelayPreset($0) }
                    )) {
                        Text("自定义输入").tag(UUID?.none)
                        ForEach(model.relayPresetSummaries) { preset in
                            Text(preset.pickerLabel).tag(UUID?.some(preset.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if let selectedPreset = wizard.selectedRelayPreset {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.cc(.control, weight: .medium))
                        .foregroundStyle(Palette.ink2)
                    Text("已选预设：\(selectedPreset.pickerLabel)")
                        .font(.cc(.footnote, weight: .medium))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("清除") {
                        withAnimation(.easeOut(duration: 0.16)) {
                            wizard.selectRelayPreset(nil)
                            if collapseOnClear {
                                wizard.relayExpanded = false
                            }
                        }
                    }
                    .buttonStyle(.ccLink)
                }
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: Radius.field, style: .continuous).fill(Palette.cardSurface))
                .hairlineBorder(RoundedRectangle(cornerRadius: Radius.field, style: .continuous), Palette.hairline2)
            } else {
                CCFormField(fieldLabel) {
                    CCTextField(text: $wizard.front,
                                placeholder: "粘贴中转链接（如 vless://、trojan://）",
                                style: .mono,
                                dot: wizard.usesRelay ? dotColor(for: wizard.frontClassification) : nil)
                } trailing: {
                    if !wizard.front.isEmpty {
                        Button("清空") {
                            withAnimation(.easeOut(duration: 0.16)) {
                                wizard.front = ""
                                if collapseOnClear {
                                    wizard.relayExpanded = false
                                }
                            }
                        }
                        .buttonStyle(.ccLink)
                    } else {
                        Color.clear.frame(width: 0, height: 22)
                    }
                }
                if case .convert(let conversion) = wizard.frontClassification {
                    ProxyConversionBox(conversion: conversion) { wizard.front = $0 }
                }
                if wizard.usesRelay {
                    Toggle("保存为常用前置中转", isOn: $wizard.saveRelayAsPreset)
                        .toggleStyle(.checkbox)
                        .font(.cc(.footnote))
                        .foregroundStyle(Palette.ink2)
                    if wizard.saveRelayAsPreset {
                        CCTextField(text: $wizard.newRelayPresetName,
                                    placeholder: "预设名称（选填，默认：\(wizard.suggestedRelayPresetName)）",
                                    error: wizard.relayPresetNameError,
                                    accessibilityLabel: "前置中转预设名称")
                    }
                }
            }
        }
    }

    private var inlineValidationNotice: (text: String, tone: NodeInput.Tone)? {
        guard !isDialFailure, wizard.nameError == nil, wizard.relayPresetNameError == nil else { return nil }
        if wizard.isSwapRelayOnly {
            guard !wizard.clearFrontRelay else { return nil }
            switch wizard.frontClassification {
            case .empty, .valid, .convert: return nil
            case .unsupported(let msg): return ("中转网络：\(msg)", .warning)
            case .invalid(let msg): return ("中转网络：\(msg)", .error)
            }
        }
        switch wizard.exitClassification {
        case .empty:
            guard wizard.usesRelay else { return nil }
            switch wizard.frontClassification {
            case .empty, .convert: return nil
            case .valid: return (NodeParseError.empty.description, .error)
            case .unsupported(let msg): return ("中转网络：\(msg)", .warning)
            case .invalid(let msg): return ("中转网络：\(msg)", .error)
            }
        case .convert:
            return nil
        case .unsupported(let msg):
            return (msg, .warning)
        case .invalid(let msg):
            return (msg, .error)
        case .valid:
            guard wizard.usesRelay else { return nil }
            switch wizard.frontClassification {
            case .empty, .valid, .convert: return nil
            case .unsupported(let msg): return ("中转网络：\(msg)", .warning)
            case .invalid(let msg): return ("中转网络：\(msg)", .error)
            }
        }
    }

    private var isDialFailure: Bool { if case .failed = wizard.dial { return true }; return false }

    @ViewBuilder private var checkRows: some View {
            // Pass each step's current state by value into ForEach's data; iterating constant
            // NodeCheckStep.allCases while reading wizard.steps inside the closure lets SwiftUI skip
            // re-invoking the closure because NodeSheetPage holds only the same wizard reference.
            let rows = NodeCheckStep.allCases.map { (step: $0, state: wizard.steps[$0.rawValue]) }
            ForEach(rows, id: \.step.rawValue) { row in
                StepRow(title: row.step.title, state: row.state)
            }
            if case .failed(let msg) = wizard.phase { ErrorNote(text: msg) }
            if case .passed = wizard.phase, let verification = wizard.spec.exitIPVerification {
                ExitIPVerificationBox(verification: verification)
            }
            if case .passed = wizard.phase, let exitRisks = wizard.spec.exitRisks {
                ForEach(exitRisks) { advisory in
                    ExitRiskAdvisoryBox(advisory: advisory)
                }
            }
            if case .passed = wizard.phase, let warning = wizard.spec.warning {
                NoteBox(tone: .amber, text: warning)
            }
            if case .passed = wizard.phase, let latencyNote = wizard.spec.latencyNote {
                NoteBox(tone: .amber, text: latencyNote)
            }
            if let note = wizard.spec.duplicateNote {
                NoteBox(tone: .amber, text: note)
            }
    }

    func footer(leading: CCSheetFooter.Action? = nil) -> CCSheetFooter {
        let cancel = CCSheetFooter.Action(title: "取消", cancels: true) { model.sheet = nil }
        switch wizard.phase {
        case .edit where wizard.createsWithoutNode:
            return CCSheetFooter(leading: leading, secondary: cancel,
                                 primary: .init(title: "创建", disabled: wizard.nameError != nil || !model.canCreateAccount) {
                wizard.createWithoutNode()
            })
        case .edit:
            let disabled = !wizard.canRunCheck
            return CCSheetFooter(leading: leading, secondary: cancel,
                                 primary: .init(title: wizard.spec.checkTitle ?? "检测", disabled: disabled) {
                wizard.runCheck()
            })
        case .checking:
            return CCSheetFooter(secondary: .init(title: wizard.spec.secondaryTitle ?? "取消", cancels: true) {
                wizard.returnToEdit()
            })
        case .building:
            return CCSheetFooter()
        case .createdIncomplete:
            return CCSheetFooter(primary: .init(title: "关闭") { model.sheet = nil })
        case .failed:
            return CCSheetFooter(leading: .init(title: "返回") { wizard.returnToEdit() },
                                 secondary: cancel,
                                 primary: .init(title: "重试", disabled: !wizard.canRetryFromFailed) {
                wizard.retryFailed()
            })
        case .passed:
            return CCSheetFooter(
                leading: .init(title: wizard.spec.secondaryTitle ?? "返回") { wizard.returnToEdit() },
                secondary: cancel,
                primary: wizard.spec.applyTitle.map { title in
                    .init(title: title, disabled: !wizard.canApplyNodeBinding) { wizard.apply() }
                }
            )
        case .ready(let id):
            return CCSheetFooter(leading: .init(title: wizard.spec.readySecondaryTitle ?? "添加文件夹…") {
                guard let rt = model.runtime(id), !model.isQuitting, model.dialog == nil,
                      case .accountEntry? = model.sheet else { return }
                model.selectedID = id
                afterDismiss.wrappedValue = { [model, weak rt, pickFolder] in
                    guard let rt, model.selected === rt, model.canPresentGlobalSheet,
                          !model.isQuitting else { return }
                    pickFolder(model, rt)
                }
                model.sheet = nil
            }, primary: .init(title: wizard.spec.readyPrimaryTitle ?? "完成") {
                model.sheet = nil
                if wizard.netMode != .offline, let rt = model.runtime(id) { model.loginInTerminal(rt) }
            })
        }
    }

    /// The link's state as a dot at the field's right end: hidden when empty, green usable, amber unsupported/convertible, red invalid.
    private func dotColor(for classification: NodeInput.Classification) -> Color? {
        switch classification.tone {
        case .neutral: return nil
        case .valid: return Palette.green
        case .warning: return Palette.amber
        case .error: return Palette.red
        }
    }
}

private struct ReplacePathTabs: View {
    @Binding var selection: NodeReplacePath

    var body: some View {
        CCSegmented(selection: $selection,
                    options: NodeReplacePath.allCases.map { .init(value: $0, title: $0.title) },
                    size: .regular30)
            .accessibilityLabel("更换方式")
    }
}

private struct PreservedExitCard: View {
    let summary: String
    let hadExistingFront: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.cc(.control, weight: .medium))
                .foregroundStyle(Palette.ink2)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary)
                    .font(.cc(.footnote, weight: .medium))
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(hadExistingFront ? "当前已启用前置中转，更换后继续经原出口访问。" : "当前为直连出口，添加前置中转不改变原出口地址。")
                    .font(.cc(.caption))
                    .foregroundStyle(Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.controlSurface))
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }
}

private struct ExitIPVerificationBox: View {
    let verification: NodeSheetSpec.ExitIPVerification

    var body: some View {
        switch verification.tone {
        case .unchanged:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.cc(.control, weight: .semibold))
                    .foregroundStyle(Palette.green)
                    .padding(.top, 2)
                Text(verification.message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.cc(.footnote))
            .lineSpacing(2)
            .foregroundStyle(Palette.greenText)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.green.opacity(0.10)))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), Palette.green.opacity(0.28))
        case .drifted:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.cc(.control, weight: .semibold))
                    .padding(.top, 2)
                Text(verification.message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.cc(.footnote))
            .lineSpacing(2)
            .foregroundStyle(Palette.dangerText)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.dangerBg))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), Palette.dangerBorder)
        case .unverified:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.cc(.control, weight: .medium))
                    .foregroundStyle(Palette.ink2)
                    .padding(.top, 2)
                Text(verification.message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.cc(.footnote))
            .lineSpacing(2)
            .foregroundStyle(Palette.ink2)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.controlSurface))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), Palette.hairline)
        }
    }
}

private struct ExitRiskAdvisoryBox: View {
    let advisory: ExitRiskAdvisory

    var body: some View {
        switch advisory.severity {
        case .high:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: advisory.kind == .flaggedIP ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.cc(.control, weight: .semibold))
                    .padding(.top, 2)
                Text(advisory.message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.cc(.footnote))
            .lineSpacing(2)
            .foregroundStyle(Palette.dangerText)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.dangerBg))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), Palette.dangerBorder)
        case .medium:
            NoteBox(tone: .amber, text: advisory.message)
        }
    }
}

private struct ProxyConversionBox: View {
    let conversion: NodeInput.Conversion
    let apply: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(conversion.hint)
                .font(.cc(.footnote))
                .foregroundStyle(Palette.natText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("按 SOCKS5 填入") { apply(conversion.socks5) }
                    .buttonStyle(.ccLink)
                    .padding(.leading, -5)
                Button("按 HTTP 填入") { apply(conversion.http) }
                    .buttonStyle(.ccLink)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.natBg))
        .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), Palette.natBorder)
    }
}

/// `.mode-tabs`: 独立网络 / 本机网络 / 离线 (order and titles from NodeSheetSpec).
private struct ModeTabs: View {
    @Binding var selection: NetworkMode

    var body: some View {
        CCSegmented(selection: $selection,
                    options: NodeSheetSpec.modeOptions.map { .init(value: $0.mode, title: $0.title) },
                    size: .regular30)
            .accessibilityLabel("网络")
    }
}

/// `.dial-ip-box`: the first hop's resolved entry IP, pinned into the link on confirm.
private struct DialIPBox: View {
    var dial: NodeWizard.Dial
    var retry: () -> Void

    var body: some View {
        switch dial {
        case .notNeeded, .resolved:
            EmptyView()
        case .resolving:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在解析服务器地址…")
                    .font(.cc(.footnote))
                    .foregroundStyle(Palette.ink3)
            }
        case .failed(let host, let message):
            HStack(alignment: .top, spacing: 8) {
                Text("找不到服务器 \(host)")
                    .help(message)
                    .font(.cc(.footnote)).foregroundStyle(Palette.dangerText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试", action: retry).buttonStyle(.cc)
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Palette.dangerBg))
            .hairlineBorder(RoundedRectangle(cornerRadius: Radius.control, style: .continuous), Palette.dangerBorder)
        }
    }
}

struct WizardProgressBar: View {
    var value: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.hairline)
                Capsule()
                    .fill(Palette.accent)
                    .frame(width: g.size.width * CGFloat(min(max(value, 0), 1)))
                    .animation(.easeOut(duration: 0.35), value: value)
            }
        }
        .frame(height: 5)
    }
}

struct StepRow: View {
    var title: String
    var state: NodeWizard.StepState

    private var isPassed: Bool { if case .ok = state { return true }; return false }

    var body: some View {
        let failed = state.isFailed
        let passed = isPassed
        HStack {
            Text(title)
            Spacer()
            switch state {
            case .waiting, .notRun: Text(state.label).foregroundStyle(Palette.ink3)
            case .running: HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(state.label) }
            case .ok:
                HStack(spacing: 5) {
                    Text(state.label)
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundStyle(Palette.greenText)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.cc(.control))
                        .foregroundStyle(Palette.green)
                }
            case .failed:
                Text(state.label).monospacedDigit()
            }
        }
        .font(.cc(.footnote))
        .foregroundStyle(failed ? Palette.dangerText : Palette.ink)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(failed ? Palette.dangerBg : (passed ? Palette.green.opacity(0.10) : Palette.controlSurface))
        )
        .animation(.easeOut(duration: 0.15), value: state.label)
    }
}
