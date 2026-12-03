import AppKit
import CCHCore
import CCHGateway
import Combine
import SwiftUI

/// New account / node flow (design-demo wizard).
/// - 新建: 先用本机网络（create → boot → ready）or 绑定固定节点（edit → dial_ip → 3-step check → create）.
/// - Existing account: 更换 (fixed_node), 配置 (offline → hot), 升级 (host_direct → restart + lock).
@MainActor
final class NodeWizard: ObservableObject {
    enum Kind { case new, replace(AccountRuntime) }
    /// What the sheet is doing, from `kind` + the account's network mode.
    enum Flavor { case new, replace, upgrade, configure }
    typealias StepState = NodeCheckState
    enum Phase: Equatable { case edit, checking, failed(String), passed, building(Double, String), ready(AccountID) }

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
    unowned let model: AppModel
    @Published var name: String
    @Published var exit: String
    @Published var twoHop = false
    @Published var front = ""
    /// 新建 only: which kind of environment to create (本机网络 first: no node needed to get going).
    @Published var netMode: NetworkMode = .fixedNode
    @Published var phase: Phase = .edit
    @Published var steps: [StepState] = [.waiting, .waiting, .waiting]
    @Published private(set) var dial: Dial = .notNeeded
    @Published private(set) var buildingName: String?
    private var result: ProxyProbe.Result?
    private var bag: Set<AnyCancellable> = []
    private var resolveGen = 0
    private var creation: Task<Void, Never>?

    init(model: AppModel, kind: Kind, prefill: String?) {
        self.model = model
        self.kind = kind
        switch kind {
        case .new: flavor = .new
        case .replace(let rt):
            switch rt.mode {
            case .fixedNode: flavor = .replace
            case .offline: flavor = .configure
            case .hostDirect: flavor = .upgrade
            }
        }
        self.exit = prefill ?? ""
        self.name = ""
        if case .replace(let rt) = kind {
            rt.$vmState.combineLatest(rt.$bootedMode).dropFirst()
                .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
        if prefill != nil { netMode = .fixedNode }
        Publishers.CombineLatest3($exit, $front, $twoHop)
            .debounce(for: .milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDial() }
            .store(in: &bag)
    }

    var isReplace: Bool { if case .replace = kind { return true }; return false }
    private var targetName: String { if case .replace(let rt) = kind { return rt.config.displayName }; return "" }
    /// Title, warning and ready-page buttons: the same derivation docs/ux/matrix/node-sheet.* is generated from.
    var canApplyNodeBinding: Bool {
        guard case .replace(let rt) = kind else { return true }
        return rt.canApplyNodeBinding
    }

    private var willRestart: Bool {
        guard flavor == .upgrade, case .replace(let rt) = kind else { return false }
        return rt.willRestartWhenApplyingNode
    }

    var spec: NodeSheetSpec {
        NodeSheetSpec.derive(NodeSheetSnapshot(flavor: flavor, netMode: netMode, phase: phase, willRestart: willRestart))
    }
    var title: String { spec.title }

    var targetDisplayName: String { targetName }

    /// Footer 「已锁定入口 IP」: the first hop is pinned to a resolved / given `dial_ip`.
    var lockedEntry: Bool {
        firstHop?.dialIP != nil || dial.resolvedIP(for: firstHopDomain) != nil
    }

    /// 新建 with 本机网络: no node at all.
    var createsWithoutNode: Bool { flavor == .new && netMode != .fixedNode }

    /// What the account is called in the app: the name as typed (any language), or 「账号 N」.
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
        while existing.contains("账号 \(n)") { n += 1 }
        return "账号 \(n)"
    }

    /// Shown as soon as the name is typed (not only after pressing 创建).
    nonisolated static func nameError(typed: String, existing: [String]) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 40 { return "名称最多 40 个字" }
        if !t.isEmpty, existing.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) { return "已有同名账号「\(t)」，换一个名称吧" }
        return nil
    }

    var nameError: String? {
        guard !isReplace else { return nil }
        return Self.nameError(typed: name, existing: model.runtimes.map(\.config.displayName))
    }

    var validationError: String? {
        if let e = nameError { return e }
        switch NodeURI.parse(exit) {
        case .failure(let e): return e.description
        case .success(let n): if let r = n.unsupportedReason { return r }
        }
        if twoHop {
            switch NodeURI.parse(front) {
            case .failure(let e): return "前置节点：\(e.description)"
            case .success(let n): if let r = n.unsupportedReason { return "前置节点：\(r)" }
            }
        }
        if case .failed(let host, _) = dial, host == firstHopDomain { return "无法解析 \(host)" }
        return nil
    }

    /// The check may only run once a domain first hop has its `dial_ip`.
    var dialReady: Bool {
        dial.isReady(for: firstHop)
    }

    /// Another account already exits via this IP (literal host now, probed IP after checking).
    var duplicateOf: AccountRuntime? {
        let ip = result?.ip ?? (try? NodeURI.parse(exit).get())?.ipv4Host
        guard let ip else { return nil }
        let me: AccountID? = { if case .replace(let rt) = kind { return rt.id }; return nil }()
        return model.runtimes.first { $0.id != me && $0.config.lastProbe?.ip == ip }
    }

    private var trimmedExit: String { exit.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedFront: String { front.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The secret as it will be stored: the first hop carries the resolved `dial_ip`.
    var secret: ProxySecret {
        var exitLink = trimmedExit
        var frontLink: String? = twoHop ? trimmedFront : nil
        if let ip = dial.resolvedIP(for: firstHopDomain) {
            if let f = frontLink { frontLink = NodeURI.withDialIP(f, ip: ip) } else { exitLink = NodeURI.withDialIP(exitLink, ip: ip) }
        }
        return ProxySecret(exit: exitLink, front: frontLink)
    }

    private var firstHop: NodeSpec? { try? NodeURI.parse(twoHop ? trimmedFront : trimmedExit).get() }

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
        let helper = Helpers.nethelper
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = Result { try DialIP.resolve(host: host, helper: helper) }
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

    nonisolated static func probe(for proxy: ProxyProbe.Endpoint) -> ProxyProbe {
        ProxyProbe(proxy: proxy, timeout: 15)
    }

    nonisolated static func checkConnectivity(probe: ProxyProbe, helper: URL?,
                                              xrayDiagnostics: () -> [String] = { [] }) throws -> ProxyProbe.Result {
        do {
            return try probe.exitIP(helper: helper)
        } catch let error as ProxyProbe.ProbeError {
            guard case .nethelper(let failure) = error, failure.code == "upstream_connect_failed" else { throw error }
            // Xray may have identified a TLS failure hidden behind a closed SOCKS stream.
            let classified = NodeCheckReport.refine(error, xrayFailures: xrayDiagnostics())
            guard classified as? ProxyProbe.ProbeError == error else { throw classified }
            return try probe.exitIP(helper: helper)
        }
    }

    /// Runs the 3 checks through the node itself (temporary Xray child, every protocol). Never direct.
    /// 1. 连通: `cch-nethelper probe-exit` — a complete, certificate-verified TLS session through
    ///    the whole chain (Xray CONNECT success alone proves nothing).
    /// 2. 出口 IP: two more `probe-exit` runs; same, non-reserved exit IP all three times.
    /// 3. DNS: `probe-dns` — the guest DNS path (TCP 8.8.8.8:53) through the same upstream.
    /// Steps run strictly in order, each with its own command. A classified failure turns the row it
    /// belongs to red; every row that didn't complete shows 「未执行」.
    func runCheck() {
        guard phase == .edit, validationError == nil, dialReady else { return }
        phase = .checking
        steps = [.running, .waiting, .waiting]
        result = nil
        let secret = self.secret
        let runDir = model.store.paths.runDir
        let logURL = runDir.appendingPathComponent("wizard-xray.log")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let xray = XraySupervisor(logURL: logURL, pidfile: XraySupervisor.pidfile(runDir: runDir, owner: "wizard"))
            defer { xray.stop(); try? FileManager.default.removeItem(at: logURL) }
            func set(_ i: NodeCheckStep, _ s: StepState) { DispatchQueue.main.async { self?.steps[i.rawValue] = s } }
            func diagnostics() -> [String] {
                usleep(150_000) // let Xray's last lines reach the classifier
                return xray.diagnostics
            }
            func fail(_ error: Error, during current: NodeCheckStep) {
                let hints = diagnostics()
                let error = NodeCheckReport.refine(error, xrayFailures: hints)
                let step = NodeCheckReport.step(for: error, during: current)
                let note = NodeCheckReport.message(for: error, at: step, xrayDiagnostics: hints)
                let label = NodeCheckReport.label(for: error)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.steps = NodeCheckReport.states(self.steps, failedAt: step, label: label)
                    self.phase = .failed(note)
                }
            }
            let ep: UpstreamEndpoint
            do {
                ep = try Upstream.start(secret, with: xray)
            } catch {
                return fail(error, during: .connectivity)
            }
            let probe = Self.probe(for: ep.probeEndpoint)
            let helper = Helpers.nethelper
            // Step 1 — a complete, certificate-verified TLS session through the chain (probe-exit).
            var ips: [String] = []
            var last: ProxyProbe.Result
            do {
                last = try Self.checkConnectivity(probe: probe, helper: helper, xrayDiagnostics: diagnostics)
            } catch {
                return fail(error, during: .connectivity)
            }
            ips.append(last.ip)
            set(.connectivity, .ok("\(last.latencyMs)ms"))
            // Step 2 — two more independent probe-exit runs: one stable, public exit.
            set(.stableIP, .running)
            for _ in 0..<2 {
                do { last = try probe.exitIP(helper: helper); ips.append(last.ip) } catch {
                    return fail(error, during: .stableIP)
                }
            }
            guard Set(ips).count == 1 else { return fail(NodeCheckError.unstableIP(ips), during: .stableIP) }
            let r = last
            // Same table the gateway enforces (exported by Rust); IPv6 exits aren't in its scope.
            if ReservedIPv4.parse(r.ip) != nil, ReservedIPv4.isReserved(r.ip) {
                return fail(NodeCheckError.reservedExit(r.ip), during: .stableIP)
            }
            set(.stableIP, .ok(r.location.isEmpty ? r.ip : r.location))
            // Step 3 — the guest's DNS path through the same upstream (probe-dns).
            set(.dns, .running)
            do { try probe.dnsCheck(helper: helper) } catch { return fail(error, during: .dns) }
            set(.dns, .ok("正常"))
            DispatchQueue.main.async { self?.result = r; self?.phase = .passed }
        }
    }

    /// 先用本机网络: no node, no secret; boots right away, then the same 「已就绪」 page as a fixed node.
    func createWithoutNode() {
        guard createsWithoutNode, nameError == nil, let id = accountID, model.canCreateAccount else { return }
        create(id: id, network: netMode, node: nil, secret: nil, probe: nil)
    }

    func apply() {
        guard phase == .passed, dialReady, canApplyNodeBinding else { return }
        let secret = self.secret
        guard let node = try? NodeURI.parse(secret.exit).get() else { return }
        switch kind {
        case .replace(let rt):
            let restarts = rt.willRestartWhenApplyingNode
            do {
                try rt.applyNewNode(secret: secret, node: node, probe: result) { [weak model] r in
                    Self.reportNodeRestart(r, model: model)
                }
                model.sheet = nil
                // A restart reports its outcome after the binding and guest startup settle.
                if !restarts { model.showToast("已切换节点") }
            } catch {
                phase = .failed("保存失败：\(error)")
            }
        case .new:
            guard let id = accountID, nameError == nil, model.canCreateAccount else { return }
            let probe = result.map { AccountConfig.Probe(ip: $0.ip, location: $0.location, isp: $0.isp, latencyMs: $0.latencyMs, checkedAt: Date()) }
            create(id: id, network: .fixedNode, node: node, secret: secret, probe: probe)
        }
    }

    private func create(id: AccountID, network: NetworkMode, node: NodeSpec?, secret: ProxySecret?, probe: AccountConfig.Probe?) {
        guard creation == nil else { return }
        let display = displayName
        let tier = model.global.defaultTier
        buildingName = display
        phase = .building(network == .fixedNode ? 0.3 : 0.35, "")
        creation = Task { [weak self, weak model] in
            guard let model else { return }
            defer { self?.creation = nil }
            do {
                let config = try await model.store.createAwaitingMedia(id: id, displayName: display, tier: tier,
                                                                       network: network, node: node, secret: secret, probe: probe)
                let rt = model.added(config)
                if network != .fixedNode { model.tab = .overview }
                self?.phase = .building(0.72, "")
                rt.start { [weak self] r in
                    guard let self else { return }
                    switch r {
                    case .success: self.phase = .ready(id)
                    case .failure(let e): self.phase = .failed("已创建，但启动失败：\(e)")
                    }
                }
            } catch {
                guard !Task.isCancelled, !model.isQuitting else { return }
                if !model.presentBaseRepair(for: error) { self?.phase = .failed("\(error)") }
            }
        }
    }

    func cancelCreation() { creation?.cancel() }

    static func reportNodeRestart(_ result: Result<Void, Error>, model: AppModel?) {
        switch result {
        case .success: model?.showToast("已切换节点")
        case .failure(let timeout as AccountRuntime.GuestStartupTimeout):
            model?.showToast(timeout.title)
        case .failure(let error as AccountRuntime.BoundNodeStartupError):
            model?.dialog = .error(error.description)
        case .failure(let error): model?.dialog = .error("绑定固定节点失败：\(error)")
        }
    }
}

struct NodeSheet: View {
    @EnvironmentObject var model: AppModel
    @StateObject var wizard: NodeWizard

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(wizard.title)
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                Spacer()
                Button { model.sheet = nil } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }
                    .buttonStyle(IconButtonStyle())
                    .disabled(isBuilding)
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)

            VStack(alignment: .leading, spacing: 14) { content }
                .font(.system(size: 13)).foregroundStyle(Palette.ink2)
                .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 20)

            Spacer(minLength: 0)

            HStack { footer }
                .frame(minHeight: 28)
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color(hex: 0xF8F9FB))
                .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: 456)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white)
        .interactiveDismissDisabled(isBuilding)
        .onDisappear { wizard.cancelCreation() }
        .fittedSheet()
    }

    private var isBuilding: Bool { if case .building = wizard.phase { return true }; return false }

    @ViewBuilder private var content: some View {
        switch wizard.phase {
        case .edit:
            if wizard.flavor == .new {
                ModeTabs(selection: $wizard.netMode)
                field("名称") {
                    NodeField(text: $wizard.name, placeholder: NodeWizard.displayName(typed: "", existing: model.runtimes.map(\.config.displayName)))
                }
                if let e = wizard.nameError {
                    Text(e).font(.system(size: 12)).foregroundStyle(Palette.red)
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
        case .building(let p, _):
            Text("正在创建「\(wizard.buildingName ?? wizard.displayName)」").bold().foregroundStyle(Palette.ink)
            WizardProgressBar(value: p)
        case .ready(let id):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundStyle(Palette.green)
                Text("\(model.runtime(id)?.config.displayName ?? id.rawValue) 已就绪").bold().foregroundStyle(Palette.ink)
                Spacer()
            }
        }
    }

    @ViewBuilder private var nodeFields: some View {
            // The only two warnings the form keeps: binding locks the account to the node (and restarts it),
            // and a different region can trip risk control on a logged-in account.
            if let warning = wizard.spec.warning {
                NoteBox(tone: .amber, text: warning)
            }
            field(wizard.twoHop ? "出口节点" : "节点") {
                NodeField(text: $wizard.exit, placeholder: "socks5://、vless://、trojan://、ss://", dot: linkDotColor)
            }
            DialIPBox(dial: wizard.dial, retry: { wizard.retryDial() })
            HStack {
                Text("两跳").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
                Spacer()
                Toggle("两跳", isOn: $wizard.twoHop.animation(.easeOut(duration: 0.16)))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(Palette.accent)
                    .labelsHidden()
            }
            if wizard.twoHop {
                field("前置节点") { NodeField(text: $wizard.front, placeholder: "vless://…@front.example.com:443?security=reality") }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if let dup = wizard.duplicateOf { NoteBox(tone: .amber, text: Self.duplicateNote(dup.config.displayName)) }
            if let err = wizard.validationError, !wizard.exit.isEmpty, !isDialFailure, err != wizard.nameError {
                Text(err).font(.system(size: 12)).foregroundStyle(Palette.red)
            }
    }

    static func duplicateNote(_ name: String) -> String { "与「\(name)」IP 相同" }

    private var isDialFailure: Bool { if case .failed = wizard.dial { return true }; return false }

    @ViewBuilder private var checkRows: some View {
            ForEach(NodeCheckStep.allCases, id: \.rawValue) { step in
                StepRow(title: step.title, state: wizard.steps[step.rawValue])
            }
            if case .failed(let msg) = wizard.phase { ErrorNote(text: msg) }
            if case .passed = wizard.phase, let warning = wizard.spec.warning {
                NoteBox(tone: .amber, text: warning)
            }
            if case .passed = wizard.phase, let dup = wizard.duplicateOf {
                NoteBox(tone: .amber, text: Self.duplicateNote(dup.config.displayName))
            }
    }

    @ViewBuilder private var footer: some View {
        switch wizard.phase {
        case .edit where wizard.createsWithoutNode:
            Spacer()
            Button("创建") { wizard.createWithoutNode() }
                .buttonStyle(.ccPrimary)
                .disabled(wizard.nameError != nil || !model.canCreateAccount)
                .keyboardShortcut(.defaultAction)
        case .edit:
            Spacer()
            Button(wizard.duplicateOf != nil ? "仍然检测" : "检测") { wizard.runCheck() }
                .buttonStyle(.ccPrimary)
                .disabled(wizard.validationError != nil || !wizard.dialReady || (!wizard.isReplace && !model.canCreateAccount))
                .keyboardShortcut(.defaultAction)
        case .checking, .building:
            Spacer()
        case .failed(let msg) where msg.hasPrefix("已创建"):
            // The account exists already (only its first boot failed): going back would create a second one.
            Spacer()
            Button("关闭") { model.sheet = nil }.buttonStyle(.ccPrimary)
        case .failed:
            Spacer()
            Button("返回") { wizard.phase = .edit; wizard.refreshDial() }.buttonStyle(.ccPrimary)
        case .passed:
            Spacer()
            if let title = wizard.spec.applyTitle {
                Button(title) { wizard.apply() }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
                    .disabled(!wizard.canApplyNodeBinding)
            }
        case .ready(let id):
            Button(wizard.spec.readySecondaryTitle ?? "添加文件夹…") {
                model.sheet = nil
                guard let rt = model.runtime(id) else { return }
                model.selectedID = id
                // The folder chooser opens once the sheet is gone.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { model.pickFolder(for: rt) }
            }
            .buttonStyle(.cc)
            Spacer()
            Button(wizard.spec.readyPrimaryTitle ?? "完成") {
                model.sheet = nil
                if wizard.netMode != .offline, let rt = model.runtime(id) { model.loginInTerminal(rt) }
            }
            .buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
    }

    /// The link's state as a dot at the field's right end: gray empty, green usable, amber unsupported, red invalid.
    private var linkDotColor: Color {
        let trimmed = wizard.exit.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return Palette.grayDot }
        switch NodeURI.parse(trimmed) {
        case .success(let n): return n.unsupportedReason == nil ? Palette.green : Palette.amber
        case .failure: return Palette.red
        }
    }

    private func field<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
            c()
        }
    }
}

/// `.mode-tabs`: 固定节点 / 本机网络 / 离线 (order and titles from NodeSheetSpec).
private struct ModeTabs: View {
    @Binding var selection: NetworkMode
    @State private var hovered: NetworkMode?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(NodeSheetSpec.modeOptions, id: \.mode) { option in
                let mode = option.mode
                let active = selection == mode
                Button { withAnimation(.easeOut(duration: 0.14)) { selection = mode } } label: {
                    Text(option.title)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active || hovered == mode ? Palette.ink : Palette.ink2)
                        .lineLimit(1).truncationMode(.tail)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.white)
                                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.10), radius: 1.25, x: 0, y: 1)
                                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06), lineWidth: 0.5))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? mode : (hovered == mode ? nil : hovered) }
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.segmentedTrack))
    }
}

/// `.dial-ip-box`: the first hop's resolved entry IP, pinned into the link on confirm.
private struct DialIPBox: View {
    var dial: NodeWizard.Dial
    var retry: () -> Void

    var body: some View {
        switch dial {
        // Resolving and pinning the entry IP is silent: it only speaks up when it fails.
        case .notNeeded, .resolving, .resolved:
            EmptyView()
        case .failed(let host, let message):
            HStack(alignment: .top, spacing: 8) {
                Text("无法解析 \(host)")
                    .help(message)
                    .font(.system(size: 12)).foregroundStyle(Color(hex: 0x991B1B))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试", action: retry).buttonStyle(.cc)
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xFEF2F2)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(hex: 0xFECACA), lineWidth: 0.5))
        }
    }
}

struct WizardProgressBar: View {
    var value: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(hex: 0xE5E7EB))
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
                        .foregroundStyle(Color(hex: 0x15803D))
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.green)
                }
            case .failed:
                Text(state.label).monospacedDigit()
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(failed ? Color(hex: 0x991B1B) : Palette.ink)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(failed ? Color(hex: 0xFEF2F2) : (passed ? Palette.green.opacity(0.08) : Color(hex: 0xF7F8FA)))
        )
        .animation(.easeOut(duration: 0.15), value: state.label)
    }
}

struct PreferencesSheet: View {
    @EnvironmentObject var model: AppModel
    /// Observed directly: a download started on the first screen keeps changing it while this sheet is open.
    @ObservedObject var setup: BaseSetup
    /// Same for the shared Claude Code download (started on the setup page or the 概览 banner).
    @ObservedObject var claudeCache: ClaudeCache

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("偏好设置")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                Spacer()
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)
            VStack(spacing: 16) {
                TierPreferenceRow(selection: Binding(get: { model.global.defaultTier }, set: { model.setTier($0) }))
                row("运行环境", baseSubtitle, mono: model.baseAvailable && !setup.phase.isDownload) {
                    HStack(spacing: 8) {
                        if let status = setup.phase.statusText {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text(status)
                            }
                            .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                        } else if model.baseAvailable {
                            HStack(spacing: 5) {
                                StatusDot(color: model.baseOutdated || model.baseUpdateAvailable || setup.installedMediaNeedsRepair ? Palette.amber : Palette.green)
                                Text(setup.installedMediaNeedsRepair ? "需要修复" : (model.baseOutdated ? "版本过旧" : (model.baseUpdateAvailable ? "有新版" : "已就绪")))
                            }
                            .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                        }
                        if model.baseUpdateAvailable && !model.baseNeedsSetup && !setup.isWorking && !setup.installedMediaNeedsRepair {
                            Button("更新") { model.updateBase() }.buttonStyle(.ccPrimary)
                        } else if let action = BaseSetup.settingsButtonTitle(phase: setup.phase, baseAvailable: model.baseAvailable,
                                                                             baseNeedsSetup: model.baseNeedsSetup,
                                                                             installedMediaNeedsRepair: setup.installedMediaNeedsRepair) {
                            Button(action) { model.sheet = .baseSetup }.buttonStyle(.ccPrimary)
                        }
                    }
                }
                if !model.baseNeedsSetup { claudeRow }
                cliRow
                updateRow
                usageRow
            }
            .padding(.horizontal, Self.horizontalPadding).padding(.top, 4).padding(.bottom, 20)
            HStack { Spacer(); Button("完成") { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction) }
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color(hex: 0xF8F9FB))
                .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white)
        .onAppear { model.refreshDiskUsage() }
    }

    private var baseSubtitle: String {
        if setup.phase.isDownload, case .working(_, let detail?, _) = setup.state { return detail }
        return BaseSetup.settingsSubtitle(phase: setup.phase, baseAvailable: model.baseAvailable, baseVersion: model.baseVersion)
    }

    static let width: CGFloat = 428
    static let horizontalPadding: CGFloat = 22

    /// The 检查更新 row's subtitle for each state.
    static func updateSubtitle(_ state: UpdateChecker.State, current: String) -> String {
        switch state {
        case .available(let v, _): return "新版本 \(v)"
        case .checking: return "正在检查…"
        case .upToDate: return "\(current) · 已是最新"
        case .rateLimited: return "检查次数用完"
        case .failed(let msg): return msg
        case .idle: return "当前 \(current)"
        }
    }

    /// 偏好设置 → Claude Code, the line under the title.
    static func claudeSubtitle(_ state: ClaudeCache.State, installed: String?) -> String {
        switch state {
        case .working(let title, let detail, _): return detail.map { "\(title) · \($0)" } ?? title
        case .failed(let msg, _): return msg
        case .idle: return installed ?? "未下载"
        }
    }

    @ViewBuilder private var claudeRow: some View {
        let failed: Bool = { if case .failed = claudeCache.state { return true }; return false }()
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude Code").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                Text(Self.claudeSubtitle(claudeCache.state, installed: claudeCache.installedVersion))
                    .font(.system(size: 12, design: claudeCache.state == .idle && claudeCache.isInstalled ? .monospaced : .default))
                    .foregroundStyle(failed ? Palette.red : Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                if case .working(_, _, let fraction?) = claudeCache.state {
                    WizardProgressBar(value: fraction).padding(.top, 4)
                }
            }
            Spacer(minLength: 12)
            if claudeCache.isWorking {
                Button("取消") { model.cancelClaudeCode() }.buttonStyle(.cc)
            } else if claudeCache.isInstalled {
                Button("更新") { model.downloadClaudeCode() }.buttonStyle(.cc)
            } else {
                Button(failed ? "重试" : "下载") { model.downloadClaudeCode() }.buttonStyle(.ccPrimary)
                    .help(ClaudeCodeText.size)
            }
        }
    }

    @ViewBuilder private var updateRow: some View {
        let state = model.maintenance.update
        row("检查更新", Self.updateSubtitle(state, current: MaintenanceCenter.appVersion)) {
            switch state {
            case .available(_, let page):
                Button("下载") { model.maintenance.openReleasePage(page) }.buttonStyle(.ccPrimary)
            case .checking:
                ProgressView().controlSize(.small)
            case .upToDate:
                Button("检查") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            case .rateLimited(let page):
                // Issue #9: GitHub's anonymous API quota is used up; the release page needs no quota.
                Button("发布页") { model.maintenance.openReleasePage(page) }.buttonStyle(.cc)
            case .failed:
                Button("重试") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            case .idle:
                Button("检查") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            }
        }
    }

    /// 磁盘占用: one total; the per-item breakdown is the row's help.
    @ViewBuilder private var usageRow: some View {
        let u = model.maintenance.usage
        row("磁盘占用", u.map { DiskUsage.format($0.total) } ?? "正在计算…") { EmptyView() }
            .help(u.map(Self.usageBreakdown) ?? "")
    }

    static func usageBreakdown(_ u: MaintenanceCenter.DiskReport) -> String {
        ([("运行环境", u.base)] + u.accounts.map { ($0.name, $0.bytes) })
            .map { "\($0.0)  \(DiskUsage.format($0.1))" }.joined(separator: "\n")
    }

    @ViewBuilder private var cliRow: some View {
        switch model.cliStatus {
        case .unavailable:
            row("终端命令 cch", "仅在 cchouse.app 中可安装") {
                HStack(spacing: 5) { StatusDot(color: Palette.grayDot); Text("不可用") }
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
            }
        case .notInstalled:
            row("终端命令 cch", "cch claude", mono: true) {
                Button("启用") { model.installCLI() }.buttonStyle(.ccPrimary)
            }
        case .stale(let at):
            row("终端命令 cch", at, mono: true) {
                HStack(spacing: 8) {
                    HStack(spacing: 5) { StatusDot(color: Palette.amber); Text("需修复") }
                        .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                    Button("修复") { model.installCLI() }.buttonStyle(.ccPrimary)
                }
            }
        case .foreign(let at):
            row("终端命令 cch", at, mono: true) {
                HStack(spacing: 5) { StatusDot(color: Palette.amber); Text("已被其他程序占用") }
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
            }
        case .installed(let at):
            VStack(alignment: .leading, spacing: 8) {
                row("终端命令 cch", at, mono: true) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) { StatusDot(color: Palette.green); Text("已安装") }
                            .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                        Button("移除") { model.uninstallCLI() }.buttonStyle(.cc)
                    }
                }
                if let hint = CLIInstaller.pathHint(for: at) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("找不到 cch？加入 ~/.zprofile：")
                            .font(.system(size: 11.5)).foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Text(hint).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.ink)
                                .textSelection(.enabled).lineLimit(1)
                            Spacer(minLength: 4)
                            Button("复制") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(hint, forType: .string)
                            }
                            .buttonStyle(.ccGhost)
                        }
                        Button("管理员安装") { model.installCLIAsAdmin() }.buttonStyle(.ccGhost)
                    }
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xF7F8FA)))
                }
            }
        }
    }

    private func row<C: View>(_ title: String, _ sub: String, mono: Bool = false, @ViewBuilder _ c: () -> C) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                Text(sub).font(.system(size: 12, design: mono ? .monospaced : .default)).foregroundStyle(Palette.ink3)
            }
            Spacer()
            c()
        }
    }
}

/// 偏好设置「新账号的配置」: title and description on top, the tiers full width below, so
/// neither has to share the sheet's width with the other (issue #7).
struct TierPreferenceRow: View {
    @Binding var selection: SizeTier

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("新账号的配置").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.ink)
                Text("仅影响新账号").font(.system(size: 12)).foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            TierSegmentedControl(selection: $selection)
        }
    }
}

/// Equal-width segments that fill the row.
struct TierSegmentedControl: View {
    @Binding var selection: SizeTier
    @Namespace private var ns

    /// Horizontal space the control itself takes: outer padding plus the gaps between segments.
    static let chrome: CGFloat = 2 * 2.5 + 2 * CGFloat(SizeTier.allCases.count - 1)

    static func title(_ tier: SizeTier) -> String { "\(tier.label) \(tier.cpus) 核 / \(tier.memoryMiB / 1024) GB" }
    static func accessibilityLabel(_ tier: SizeTier) -> String {
        "\(tier.label)：\(tier.cpus) 核 CPU，\(tier.memoryMiB / 1024) GB 内存"
    }

    static func segmentLabel(_ tier: SizeTier, active: Bool) -> some View {
        Text(title(tier))
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .lineLimit(1)
            .padding(.horizontal, 12)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SizeTier.allCases, id: \.self) { tier in
                let active = selection == tier
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) { selection = tier }
                } label: {
                    Self.segmentLabel(tier, active: active)
                        .foregroundStyle(active ? Palette.ink : Palette.ink2)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(Color.white)
                                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.09), radius: 2, x: 0, y: 1)
                                    .matchedGeometryEffect(id: "tier", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.accessibilityLabel(tier))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(2.5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(hex: 0xEEF1F6)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("新账号的配置")
    }
}

/// Native alerts for 关机 / 重置 / 删除 / 允许访问文件夹 / 敏感目录警示.
struct DialogsModifier: ViewModifier {
    @EnvironmentObject var model: AppModel

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { model.dialog != nil }, set: { if !$0 { dismiss() } }), presenting: model.dialog) { d in
            switch d {
            case .shutdown(let rt):
                Button("取消", role: .cancel) {}
                Button("关机") { model.shutdown(rt) }
            case .reset(let rt):
                Button("取消", role: .cancel) {}
                Button("重置", role: .destructive) { model.reset(rt) }
            case .upgrade(let rt, let target):
                Button("取消", role: .cancel) {}
                Button("升级") { model.upgrade(rt, confirmedTarget: target) }
            case .delete(let rt):
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { model.delete(rt) }
            case .folderWarning(let rt, let snap, _, let alias):
                Button("取消", role: .cancel) {}
                Button("仍然添加", role: .destructive) { model.addFolder(snap, to: rt, sensitiveAck: true, alias: alias) }
            case .error:
                Button("好", role: .cancel) {}
            case .recoveryError:
                Button("在访达中显示") { model.revealRecoveryAccounts() }
                Button("好", role: .cancel) {}
            }
        } message: { d in
            switch d {
            case .shutdown: Text(Self.shutdownMessage)
            case .reset: Text(Self.resetMessage)
            case .upgrade: Text(Self.upgradeMessage)
            case .delete: Text(Self.deleteMessage)
            case .folderWarning(_, _, let w, _): Text(w.message)
            case .error(let m), .recoveryError(let m): Text(m)
            }
        }
    }

    private func dismiss() { model.dialog = nil }

    /// One sentence per alert. Keep the scope of data loss explicit.
    static let shutdownMessage = "会结束正在运行的任务。"
    static let resetMessage = "将清空客机内所有文件，节点与共享文件夹保留。"
    static let upgradeMessage = "将清除未迁移文件与浏览器登录态。"
    static let deleteMessage = "不可恢复。Mac 上的文件不受影响。"

    private var title: String {
        switch model.dialog {
        case .shutdown(let rt)?: return "关闭 \(rt.config.displayName)？"
        case .reset(let rt)?: return "重置 \(rt.config.displayName)？"
        case .upgrade(let rt, let target)?: return "升级 \(rt.config.displayName) 的环境至 \(target.version)？"
        case .delete(let rt)?: return "删除 \(rt.config.displayName)？"
        case .folderWarning?: return "共享敏感目录？"
        case .error?: return "出错了"
        case .recoveryError?: return "需要恢复账号"
        case nil: return ""
        }
    }
}

extension View {
    @ViewBuilder func fittedSheet() -> some View {
        if #available(macOS 15.0, *) {
            self.presentationSizing(.fitted)
        } else {
            self
        }
    }
}
