import AppKit
import CCHCore
import CCHGateway
import Combine
import SwiftUI

/// New account / node flow (design-demo 3-mode wizard).
/// - 新建: 固定节点（edit → dial_ip → 3-step check → create）, 暂不配置（离线）or 本机网络（未隔离 IP）.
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
    }

    let kind: Kind
    let flavor: Flavor
    unowned let model: AppModel
    @Published var name: String
    @Published var exit: String
    @Published var twoHop = false
    @Published var front = ""
    /// 新建 only: which kind of environment to create.
    @Published var netMode: NetworkMode = .fixedNode
    @Published var phase: Phase = .edit
    @Published var steps: [StepState] = [.waiting, .waiting, .waiting]
    @Published var elapsed = 0
    @Published private(set) var dial: Dial = .notNeeded
    private var result: ProxyProbe.Result?
    private var timer: Timer?
    private var bag: Set<AnyCancellable> = []
    private var resolveGen = 0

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
        var n = model.runtimes.count + 1
        while model.runtimes.contains(where: { $0.id.rawValue == String(format: "cc%02d", n) }) { n += 1 }
        self.name = String(format: "cc%02d", n)
        Publishers.CombineLatest3($exit, $front, $twoHop)
            .debounce(for: .milliseconds(450), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshDial() }
            .store(in: &bag)
    }

    var isReplace: Bool { if case .replace = kind { return true }; return false }
    private var targetName: String { if case .replace(let rt) = kind { return rt.config.displayName }; return "" }
    var title: String {
        switch flavor {
        case .new: return "新建账号"
        case .replace: return "更换 \(targetName) 的节点"
        case .upgrade: return "升级 \(targetName) 为固定节点"
        case .configure: return "为 \(targetName) 配置固定节点"
        }
    }

    var targetDisplayName: String { targetName }

    /// Footer 「已锁定入口 IP」: the first hop is pinned to a resolved / given `dial_ip`.
    var lockedEntry: Bool {
        if case .resolved = dial { return true }
        let link = twoHop ? trimmedFront : trimmedExit
        return (try? NodeURI.parse(link).get())?.dialIP != nil
    }

    /// 新建 with 暂不配置 / 本机网络: no node at all.
    var createsWithoutNode: Bool { flavor == .new && netMode != .fixedNode }

    var exitPreview: String { NodeURI.preview(exit) }
    var accountID: AccountID? { AccountID(name.trimmingCharacters(in: .whitespaces)) ?? AccountID.slug(from: name) }

    var nameError: String? {
        guard !isReplace else { return nil }
        guard let id = accountID else { return "名称需为小写字母、数字或 -（最多 32 位）" }
        if model.runtime(id) != nil { return "名称 \(id) 已被使用" }
        return nil
    }

    var validationError: String? {
        if let e = nameError { return e }
        switch NodeURI.parse(exit) {
        case .failure(let e): return e.description
        case .success(let n): if let r = n.unsupportedReason { return r }
        }
        if twoHop {
            switch NodeURI.parse(front) {
            case .failure(let e): return "加密前置：\(e.description)"
            case .success(let n): if let r = n.unsupportedReason { return "加密前置：\(r)" }
            }
        }
        if case .failed(let host, let msg) = dial { return "入口域名 \(host) 解析失败：\(msg)" }
        return nil
    }

    /// The check may only run once a domain first hop has its `dial_ip`.
    var dialReady: Bool {
        switch dial {
        case .notNeeded, .resolved: return true
        case .resolving, .failed: return false
        }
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
        if case .resolved(_, let ip, _) = dial {
            if let f = frontLink { frontLink = NodeURI.withDialIP(f, ip: ip) } else { exitLink = NodeURI.withDialIP(exitLink, ip: ip) }
        }
        return ProxySecret(exit: exitLink, front: frontLink)
    }

    /// Host of the first hop when it is a domain without a pinned `dial_ip`.
    private var firstHopDomain: String? {
        let link = twoHop ? trimmedFront : trimmedExit
        guard case .success(let n) = NodeURI.parse(link), n.dialIP == nil,
              !IPv4.isLiteral(n.host), !n.host.contains(":") else { return nil }
        return n.host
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
                switch r {
                case .success(let v): self.dial = .resolved(host: host, ip: v.ip, source: v.source)
                case .failure(let e): self.dial = .failed(host: host, message: "\(e)")
                }
            }
        }
    }

    func retryDial() { resolveGen += 1; dial = .notNeeded; refreshDial() }

    /// Runs the 3 checks through the node itself (temporary Xray child, every protocol). Never direct.
    /// 1. 节点连通性: `cch-nethelper probe-exit` — a complete, certificate-verified TLS session through
    ///    the whole chain (Xray CONNECT success alone proves nothing).
    /// 2. 连续 3 次 IP 一致: two more `probe-exit` runs; same, non-reserved exit IP all three times.
    /// 3. 网址查询也走节点: `probe-dns` — the guest DNS path (TCP 8.8.8.8:53) through the same upstream.
    /// Steps run strictly in order, each with its own command. A classified failure turns the row it
    /// belongs to red; every row that didn't complete shows 「未执行」.
    func runCheck() {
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
            func fail(_ error: Error, during current: NodeCheckStep) {
                usleep(150_000) // let Xray's last lines reach the classifier
                let error = NodeCheckReport.refine(error, xrayFailures: xray.diagnostics)
                let step = NodeCheckReport.step(for: error, during: current)
                let note = NodeCheckReport.message(for: error, at: step, xrayDiagnostics: xray.diagnostics)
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
            let probe = ProxyProbe(proxy: ep.probeEndpoint)
            let helper = Helpers.nethelper
            // Step 1 — a complete, certificate-verified TLS session through the chain (probe-exit).
            var ips: [String] = []
            var last: ProxyProbe.Result
            do { last = try probe.exitIP(helper: helper) } catch { return fail(error, during: .connectivity) }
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

    /// 创建离线环境 / 创建本机网络环境: no node, no secret; boots right away.
    func createWithoutNode() {
        guard createsWithoutNode, nameError == nil, let id = accountID, model.baseAvailable else { return }
        let display = name.trimmingCharacters(in: .whitespaces).isEmpty ? id.rawValue : name.trimmingCharacters(in: .whitespaces)
        do {
            let config = try model.store.create(id: id, displayName: display, tier: model.global.defaultTier,
                                                network: netMode, node: nil, secret: nil, probe: nil)
            let rt = model.added(config)
            model.sheet = nil
            model.tab = .overview
            rt.start()
            model.showToast(netMode == .offline ? "已创建离线环境 \(display)" : "已创建本机网络环境 \(display)")
        } catch {
            phase = .failed("\(error)")
        }
    }

    func apply() {
        let secret = self.secret
        guard let node = try? NodeURI.parse(secret.exit).get() else { return }
        switch kind {
        case .replace(let rt):
            let name = rt.config.displayName
            let flavor = self.flavor
            let restarts = flavor == .upgrade && rt.vmState != .stopped
            do {
                try rt.applyNewNode(secret: secret, node: node, probe: result) { [weak model] r in
                    guard case .success = r else { return }
                    model?.showToast("\(name) 已升级为固定节点并锁定零直连")
                }
                model.sheet = nil
                switch flavor {
                case .upgrade where !restarts: model.showToast("\(name) 已升级为固定节点并锁定零直连")
                case .upgrade: break // toast once the restart finishes
                case .configure: model.showToast("\(name) 已配置固定节点")
                default: model.showToast("\(name) 节点已更换")
                }
            } catch {
                phase = .failed("保存失败：\(error)")
            }
        case .new:
            guard let id = accountID else { return }
            let display = name.trimmingCharacters(in: .whitespaces).isEmpty ? id.rawValue : name.trimmingCharacters(in: .whitespaces)
            phase = .building(0.3, "正在核验系统底包并锁定入口 IP…")
            elapsed = 0
            timer = mainTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.elapsed += 1 }
            let probe = result.map { AccountConfig.Probe(ip: $0.ip, location: $0.location, isp: $0.isp, latencyMs: $0.latencyMs, checkedAt: Date()) }
            do {
                let config = try model.store.create(id: id, displayName: display, tier: model.global.defaultTier,
                                                    network: .fixedNode, node: node, secret: secret, probe: probe)
                let rt = model.added(config)
                phase = .building(0.72, "正在启动零直连隔离环境…")
                rt.start { [weak self] r in
                    guard let self else { return }
                    self.timer?.invalidate()
                    switch r {
                    case .success: self.phase = .ready(id)
                    case .failure(let e): self.phase = .failed("已创建，但启动失败：\(e)")
                    }
                }
            } catch {
                timer?.invalidate()
                phase = .failed("\(error)")
            }
        }
    }

    deinit { timer?.invalidate() }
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

            HStack { footer }
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color(hex: 0xF8F9FB))
                .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: 456)
        .background(Color.white)
        .interactiveDismissDisabled(isBuilding)
    }

    private var isBuilding: Bool { if case .building = wizard.phase { return true }; return false }

    @ViewBuilder private var content: some View {
        switch wizard.phase {
        case .edit:
            if wizard.flavor == .new {
                ModeTabs(selection: $wizard.netMode)
                Text("还没有代理节点？可直接选「本机网络」先体验，稍后随时升级为固定节点；「离线」模式无法首次下载 Claude Code。")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.ink3).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                field("名称") { NodeField(text: $wizard.name, placeholder: "cc01") }
                if let e = wizard.nameError, wizard.createsWithoutNode { Text(e).font(.system(size: 12)).foregroundStyle(Palette.red) }
            }
            if wizard.createsWithoutNode {
                if wizard.netMode == .offline {
                    NoteBox(tone: .neutral, text: "先创建离线隔离环境（无外网连接），可先挂载项目文件夹熟悉环境；离线时无法首次下载 Claude Code。随时在概览页配置固定节点并锁定零直连。")
                } else {
                    NoteBox(tone: .amber, text: "仅隔离文件与环境，出口走 Mac 本机网络；随时可升级为固定节点并锁定零直连。")
                }
            } else {
                nodeFields
            }
        case .checking, .failed, .passed:
            if wizard.createsWithoutNode, case .failed(let msg) = wizard.phase {
                ErrorNote(text: msg)
            } else {
                checkRows
            }
        case .building(let p, let msg):
            buildingRows(p, msg)
        case .ready(let id):
            HStack {
                Text("正在创建 \(id.rawValue)").bold().foregroundStyle(Palette.ink)
                Spacer()
                Text(String(format: "%02d:%02d", wizard.elapsed / 60, wizard.elapsed % 60))
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.ink3)
            }
            WizardProgressBar(value: 1)
            Text("\(id.rawValue) 已就绪").font(.system(size: 12.5))
        }
    }

    @ViewBuilder private var nodeFields: some View {
            if wizard.flavor == .upgrade {
                NoteBox(tone: .amber, text: "", attributed: Self.upgradeNote(wizard.targetDisplayName))
            } else if wizard.flavor == .replace {
                NoteBox(tone: .amber, text: "已登录的账号更换不同地区的 IP 存在风控风险。")
            }
            field(wizard.twoHop ? "固定出口节点" : "节点链接") { NodeField(text: $wizard.exit, placeholder: "socks5://、vless://、trojan://、ss://") }
            HStack(spacing: 8) {
                StatusDot(color: previewDotColor, size: 6.5)
                Text(wizard.exitPreview)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(wizard.exit.trimmingCharacters(in: .whitespaces).isEmpty ? Palette.ink3 : Palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xF4F6F9)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
            DialIPBox(dial: wizard.dial, retry: { wizard.retryDial() })

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("使用两跳节点")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Palette.ink)
                        Text("先经加密前置中转，再从固定出口访问")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.ink3)
                    }
                    Spacer()
                    Toggle("", isOn: $wizard.twoHop.animation(.easeOut(duration: 0.16)))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .tint(Palette.accent)
                        .labelsHidden()
                }
                if wizard.twoHop {
                    field("加密前置") { NodeField(text: $wizard.front, placeholder: "vless://…@front.example.com:443?security=reality") }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(hex: 0xF7F8FA)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
            if let dup = wizard.duplicateOf { NoteBox(tone: .amber, text: "\(dup.config.displayName) 也在使用这个 IP") }
            if let err = wizard.validationError, !wizard.exit.isEmpty, !isDialFailure { Text(err).font(.system(size: 12)).foregroundStyle(Palette.red) }
    }

    private var isDialFailure: Bool { if case .failed = wizard.dial { return true }; return false }

    static func upgradeNote(_ name: String) -> AttributedString {
        var bold = AttributedString(name)
        bold.font = .system(size: 12.5, weight: .semibold)
        return AttributedString("升级后将重启 ") + bold + AttributedString(" 环境并锁定零直连，流量全部切入固定节点网关。")
    }

    @ViewBuilder private var checkRows: some View {
            ForEach(NodeCheckStep.allCases, id: \.rawValue) { step in
                StepRow(title: step.title, state: wizard.steps[step.rawValue])
            }
            if case .failed(let msg) = wizard.phase { ErrorNote(text: msg) }
            if case .passed = wizard.phase, let dup = wizard.duplicateOf {
                NoteBox(tone: .amber, text: "\(dup.config.displayName) 也在使用这个 IP")
            }
    }

    @ViewBuilder private func buildingRows(_ p: Double, _ msg: String) -> some View {
            HStack {
                Text("正在创建 \(wizard.accountID?.rawValue ?? "")").bold().foregroundStyle(Palette.ink)
                Spacer()
                Text(String(format: "%02d:%02d", wizard.elapsed / 60, wizard.elapsed % 60))
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.ink3)
            }
            WizardProgressBar(value: p)
            Text(msg).font(.system(size: 12.5))
    }

    @ViewBuilder private var footer: some View {
        switch wizard.phase {
        case .edit where wizard.createsWithoutNode:
            if !model.baseAvailable {
                getBaseLink
            } else if wizard.netMode == .offline {
                Text("无外网 · 零泄露风险").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
            } else {
                Text("未隔离出口 IP").font(.system(size: 11.5)).foregroundStyle(Palette.amber)
            }
            Spacer()
            Button(wizard.netMode == .offline ? "创建离线环境" : "创建本机网络环境") { wizard.createWithoutNode() }
                .buttonStyle(wizard.netMode == .offline ? CCButtonStyle(kind: .primary) : CCButtonStyle(kind: .amber))
                .disabled(wizard.nameError != nil || !model.baseAvailable)
                .keyboardShortcut(.defaultAction)
        case .edit:
            if !wizard.isReplace && !model.baseAvailable {
                getBaseLink
            } else {
                Text(wizard.lockedEntry ? "已锁定入口 IP" : "零直连网关隔离").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
            }
            Spacer()
            Button(wizard.duplicateOf != nil ? "仍然检测" : "检测节点") { wizard.runCheck() }
                .buttonStyle(.ccPrimary)
                .disabled(wizard.validationError != nil || !wizard.dialReady || (!wizard.isReplace && !model.baseAvailable))
                .keyboardShortcut(.defaultAction)
        case .checking:
            Text("正在检测…").font(.system(size: 12)).foregroundStyle(Palette.ink3)
            Spacer()
        case .failed:
            Spacer()
            Button(wizard.createsWithoutNode ? "返回" : "修改节点") { wizard.phase = .edit; wizard.refreshDial() }.buttonStyle(.ccPrimary)
        case .passed:
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.green)
                Text("检测通过")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(hex: 0x15803D))
            }
            Spacer()
            Button(applyTitle) { wizard.apply() }
                .buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        case .building:
            Spacer()
        case .ready(let id):
            Spacer()
            Button("打开浏览器") {
                model.sheet = nil
                model.selectedID = id
                model.setTab(.browser)
            }
            .buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction)
        }
    }

    private var getBaseLink: some View {
        Button { model.sheet = .baseSetup } label: {
            HStack(spacing: 3) {
                Text("未安装系统底包 · 去获取")
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11.5)).foregroundStyle(Palette.amber)
        }
        .buttonStyle(.plain)
    }

    private var previewDotColor: Color {
        let trimmed = wizard.exit.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return Palette.grayDot }
        switch NodeURI.parse(trimmed) {
        case .success(let n): return n.unsupportedReason == nil ? Palette.green : Palette.amber
        case .failure: return Palette.red
        }
    }

    private var applyTitle: String {
        switch wizard.flavor {
        case .upgrade: return "重启并升级 \(wizard.targetDisplayName)"
        case .configure, .replace: return "应用到 \(wizard.targetDisplayName)"
        case .new: return "创建 \(wizard.accountID?.rawValue ?? "")"
        }
    }

    private func field<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
            c()
        }
    }
}

/// `.mode-tabs`: 固定节点（推荐）/ 暂不配置（离线）/ 本机网络（未隔离 IP）.
private struct ModeTabs: View {
    @Binding var selection: NetworkMode
    @State private var hovered: NetworkMode?
    private static let order: [(NetworkMode, String)] = [(.fixedNode, "固定节点（推荐）"), (.offline, "暂不配置（离线）"), (.hostDirect, "本机网络（未隔离 IP）")]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.order, id: \.0) { mode, title in
                let active = selection == mode
                Button { withAnimation(.easeOut(duration: 0.14)) { selection = mode } } label: {
                    Text(title)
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
        case .notNeeded:
            EmptyView()
        case .resolving(let host):
            box(icon: AnyView(ProgressView().controlSize(.mini).frame(width: 13, height: 13))) {
                Text("正在解析入口域名 ") + code(host) + Text("（物理网卡 DoH，仅此一次）…")
            }
        case .resolved(let host, let ip, _):
            box(icon: AnyView(Image(systemName: "checkmark.shield").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(hex: 0x1D4ED8)))) {
                Text("已解析入口 IP（") + code("dial_ip") + Text("）：") + code(ip) + Text("（来自 \(host)，确认后锁定，运行时零宿主 DNS）")
            }
        case .failed(let host, let message):
            HStack(alignment: .top, spacing: 8) {
                Text("入口域名 \(host) 解析失败：\(message)")
                    .font(.system(size: 12)).foregroundStyle(Color(hex: 0x991B1B))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重新解析", action: retry).buttonStyle(.cc)
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xFEF2F2)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(hex: 0xFECACA), lineWidth: 0.5))
        }
    }

    private func code(_ s: String) -> Text {
        Text(s).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundColor(Color(hex: 0x1D4ED8))
    }

    private func box(icon: AnyView, @ViewBuilder text: () -> Text) -> some View {
        HStack(alignment: .top, spacing: 8) {
            icon.padding(.top, 1)
            text()
                .font(.system(size: 12))
                .foregroundStyle(Color(hex: 0x1E40AF))
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xEFF6FF)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(hex: 0xBFDBFE), lineWidth: 0.5))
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

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("偏好设置")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(Palette.ink)
                Spacer()
                Button { model.sheet = nil } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }
                    .buttonStyle(IconButtonStyle())
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)
            VStack(spacing: 16) {
                row("默认档位", "新建账号的 CPU 与内存") {
                    TierSegmentedControl(selection: Binding(get: { model.global.defaultTier }, set: { model.setTier($0) }))
                }
                row("剪贴板同步", "仅前台账号的浏览器页，纯文本 ≤ 1 MiB") {
                    Toggle("", isOn: Binding(get: { model.global.clipboardSync }, set: { model.setClipboardSync($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(Palette.green)
                }
                row("节点密钥存储", "数据目录 secrets/，不进客机、不进 Git") {
                    HStack(spacing: 5) {
                        StatusDot(color: model.store.secrets.kind == .file ? Palette.green : Palette.amber)
                        Text(model.store.secrets.kind.label)
                    }
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                }
                row("系统底包", model.baseAvailable ? (model.baseVersion ?? "未知版本") : "未安装", mono: model.baseAvailable) {
                    HStack(spacing: 8) {
                        if model.baseAvailable {
                            HStack(spacing: 5) {
                                StatusDot(color: model.baseOutdated ? Palette.amber : Palette.green)
                                Text(model.baseOutdated ? "版本过旧" : "已就绪")
                            }
                            .font(.system(size: 12)).foregroundStyle(Palette.ink2)
                        }
                        Button(model.baseNeedsSetup ? (model.baseAvailable ? "更新…" : "获取…") : "替换…") { model.sheet = .baseSetup }
                            .buttonStyle(model.baseNeedsSetup ? .ccPrimary : .cc)
                    }
                }
                cliRow
                updateRow
                row("诊断包", "零凭据、已脱敏，可附到 Issue") {
                    Button(model.maintenance.exporting ? "正在导出…" : "导出诊断包…") { model.exportDiagnostics() }
                        .buttonStyle(.cc)
                        .disabled(model.maintenance.exporting)
                }
                usageRow
            }
            .padding(.horizontal, 22).padding(.top, 4).padding(.bottom, 20)
            HStack { Spacer(); Button("完成") { model.sheet = nil }.buttonStyle(.ccPrimary).keyboardShortcut(.defaultAction) }
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color(hex: 0xF8F9FB))
                .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 0.5) }
        }
        .frame(width: 428)
        .background(Color.white)
        .onAppear { model.refreshDiskUsage() }
    }

    @ViewBuilder private var updateRow: some View {
        let current = MaintenanceCenter.appVersion
        switch model.maintenance.update {
        case .available(let v, let page):
            row("检查更新", "当前 \(current) · 新版本 \(v)") {
                Button("前往下载") { model.maintenance.openReleasePage(page) }.buttonStyle(.ccPrimary)
            }
        case .checking:
            row("检查更新", "当前 \(current) · 正在访问 GitHub…") {
                ProgressView().controlSize(.small)
            }
        case .upToDate(let latest):
            row("检查更新", "当前 \(current) · 已是最新（\(latest)）") {
                Button("再次检查") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            }
        case .failed(let msg):
            row("检查更新", msg) {
                Button("重试") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            }
        case .idle:
            row("检查更新", "当前 \(current) · 只在点击时访问 GitHub") {
                Button("检查更新") { model.maintenance.checkForUpdates() }.buttonStyle(.cc)
            }
        }
    }

    @State private var showUninstall = false

    @ViewBuilder private var usageRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("磁盘占用", model.maintenance.usage.map { "各项合计 \(DiskUsage.format($0.total))（按克隆统计）" } ?? "正在计算…") {
                Button(showUninstall ? "收起" : "如何干净卸载") { showUninstall.toggle() }.buttonStyle(.ccGhost)
            }
            if let u = model.maintenance.usage {
                VStack(alignment: .leading, spacing: 3) {
                    usageLine("系统底包", u.base)
                    ForEach(Array(u.accounts.enumerated()), id: \.offset) { _, a in usageLine(a.name, a.bytes) }
                    Text("各账号磁盘是系统底包的 APFS 克隆，与底包共享数据块：单项按克隆统计，Mac 上的实际总占用远小于各项之和。")
                        .font(.system(size: 11)).foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 3)
                }
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xF7F8FA)))
            }
            if showUninstall {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(model.maintenance.uninstallSteps.enumerated()), id: \.offset) { i, step in
                        Text("\(i + 1). \(step)").font(.system(size: 11.5)).foregroundStyle(Palette.ink2)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 11).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: 0xF7F8FA)))
            }
        }
    }

    private func usageLine(_ name: String, _ bytes: Int64) -> some View {
        HStack {
            Text(name).font(.system(size: 11.5)).foregroundStyle(Palette.ink2).lineLimit(1)
            Spacer()
            Text(DiskUsage.format(bytes)).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.ink3)
        }
    }

    @ViewBuilder private var cliRow: some View {
        switch model.cliStatus {
        case .unavailable:
            row("终端命令 cch", "仅在 cchouse.app 中可安装") {
                HStack(spacing: 5) { StatusDot(color: Palette.grayDot); Text("不可用") }
                    .font(.system(size: 12)).foregroundStyle(Palette.ink2)
            }
        case .notInstalled:
            row("终端命令 cch", "软链到 /usr/local/bin，无权限时放到 ~/.local/bin") {
                Button("安装 cch 命令行工具") { model.installCLI() }.buttonStyle(.ccPrimary)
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
                        Text("/usr/local/bin 需要管理员权限，已装到 ~/.local/bin。若终端找不到 cch，把下面一行加入 ~/.zshrc：")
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
                        Button("改用管理员权限安装到 /usr/local/bin") { model.installCLIAsAdmin() }.buttonStyle(.ccGhost)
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

private struct TierSegmentedControl: View {
    @Binding var selection: SizeTier
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SizeTier.allCases, id: \.self) { tier in
                let active = selection == tier
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) { selection = tier }
                } label: {
                    Text(tier.label)
                        .font(.system(size: 12, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? Palette.ink : Palette.ink2)
                        .padding(.horizontal, 12)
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
            }
        }
        .padding(2.5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(hex: 0xEEF1F6)))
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
            case .upgrade(let rt):
                Button("取消", role: .cancel) {}
                Button("升级") { model.upgrade(rt) }
            case .delete(let rt):
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { model.delete(rt) }
            case .folderWarning(let rt, let snap, _, let alias):
                Button("取消", role: .cancel) {}
                Button("仍然添加", role: .destructive) { model.addFolder(snap, to: rt, sensitiveAck: true, alias: alias) }
            case .error:
                Button("好", role: .cancel) {}
            }
        } message: { d in
            switch d {
            case .shutdown: Text("终端里还有运行中的会话，关机会结束当前任务，Claude 登录状态会保留。")
            case .reset(let rt): Text("会清除 \(rt.config.displayName) 的登录状态与临时软件；节点与项目文件夹会保留。")
            case .upgrade(let rt): Text("用新版系统底包重建 \(rt.config.displayName) 的环境：Claude Code 登录态（~/.claude、~/.claude.json）、节点与项目文件夹（~/share）会保留，内置浏览器里的网页登录不保留、需重新登录；客机里自行安装的软件和 ~/share 以外的其他文件会被清除。过程中会自动启动、重启一次；任何一步失败都会回滚到升级前的环境。")
            case .delete: Text("会删除该账号的隔离环境与登录状态，不可恢复。项目文件夹里的本机代码不受影响。")
            case .folderWarning(_, _, let w, _): Text(w.message)
            case .error(let m): Text(m)
            }
        }
    }

    private func dismiss() { model.dialog = nil }

    private var title: String {
        switch model.dialog {
        case .shutdown(let rt)?: return "关闭 \(rt.config.displayName)？"
        case .reset(let rt)?: return "重置 \(rt.config.displayName)？"
        case .upgrade(let rt)?: return "升级 \(rt.config.displayName) 的环境？"
        case .delete(let rt)?: return "删除 \(rt.config.displayName)？"
        case .folderWarning?: return "共享敏感目录？"
        case .error?: return "出错了"
        case nil: return ""
        }
    }
}
