import CCHCore
import Foundation

/// Presentation only. A retry is not a new outage, and a tab switch does not reset the clock.
struct NetworkNoticeState {
    var deadline: ContinuousClock.Instant?
    var problem: NetworkNotice?
    var manualGeneration: Int?
    var retryRefusal: String?

    mutating func begin(at now: ContinuousClock.Instant) {
        if deadline == nil { deadline = now + .seconds(60) }
    }

    func notice(at now: ContinuousClock.Instant) -> NetworkNotice {
        if let problem { return problem }
        if let deadline, now >= deadline { return .failed }
        return .reconnecting
    }
}

enum NetworkNotice: Hashable {
    case connecting, wake, reconnecting, retrying, failed, restart
    case authentication, dns, settings, missingComponent, hostOffline
    case changed(String, String), flagged(String, String)

    static func problem(for error: Error) -> Self {
        guard let probe = error as? ProxyProbe.ProbeError else { return .settings }
        switch probe {
        case .helperMissing: return .missingComponent
        case .nethelper(let failure) where failure.kind == .proxyAuth: return .authentication
        case .nethelper(let failure) where failure.kind == .dnsHijack: return .dns
        default: return .settings
        }
    }

    var title: String {
        switch self {
        case .connecting: "正在连接网络…"
        case .wake: "正在核对出口…"
        case .reconnecting: "正在重连…"
        case .retrying: "正在重试…"
        case .failed: "连不上网络"
        case .restart: "网络异常，请先保存工作"
        case .authentication: "请核对网络用户名和密码"
        case .dns: "网址解析被改写，请更换网络"
        case .settings: "请检查网络设置"
        case .missingComponent: "请重新安装 cchouse"
        case .hostOffline: "这台 Mac 没有联网"
        case .changed(let old, let new): "出口 IP 变了（\(old) → \(new)）"
        case .flagged(let ip, let reason): "出口 \(ip) 已标记为「\(reason)」"
        }
    }

    var lineTitle: String { self == .reconnecting ? "网络断了，正在重连…" : title }

    var subtitle: String {
        let paused = AccountPhase.pausedDisconnected.label
        switch self {
        case .reconnecting: return paused + "，连上后自动恢复"
        case .failed: return paused + "，可换线路或稍后再试"
        case .hostOffline: return paused + "，恢复后自动重连"
        default: return paused
        }
    }

    var retryTitle: String? {
        switch self {
        case .changed: "确认并重连"
        case .flagged: "仍要重连"
        case .failed, .authentication, .dns, .settings: "重试"
        default: nil
        }
    }

    var busy: Bool {
        switch self {
        case .connecting, .wake, .reconnecting, .retrying, .hostOffline: true
        default: false
        }
    }
}

extension AccountRuntime {
    func networkNotice(at now: ContinuousClock.Instant = .now) -> NetworkNotice {
        if gatewayFlushFailed { return .restart }
        if holdForUser { return noticeState.problem ?? .settings }
        if bindingRetry != nil { return .settings }
        if showsWakeVerification { return .wake }
        if pendingHostPath?.satisfied == false { return .hostOffline }
        if showsConnecting { return .connecting }
        if noticeState.manualGeneration == netGeneration { return .retrying }
        return noticeState.notice(at: now)
    }
}

extension AppModel {
    func retryNetwork(_ rt: AccountRuntime, for notice: NetworkNotice) {
        guard selected === rt, rt.showsDisconnect, rt.networkNotice() == notice else { return }
        rt.noticeState.retryRefusal = nil
        rt.reconnectNow()
        if let refusal = rt.noticeState.retryRefusal { showToast(refusal) }
    }
}
