import CCHCore
import Foundation

/// 出口 IP 风险标记 (flag / unflag) and the same-exit pause prompt, behind AppModel's facade.
/// The published records stay on AppModel so views and the control socket keep observing them there.
@MainActor
final class NetworkPolicyCoordinator {
    private unowned let model: AppModel

    init(model: AppModel) { self.model = model }

    func flaggedExitRecord(for ip: String?) -> FlaggedExitRecord? {
        guard let ip, let normalized = FlaggedExitStore.normalizeIP(ip) else { return nil }
        return model.flaggedExitRecords[normalized]
    }

    /// Other running online `fixed_node` environments sharing the exact same exit IP.
    func otherOnlineFixedRuntimesSharingExitIP(_ ip: String, excluding sourceID: AccountID) -> [AccountRuntime] {
        guard let normalized = FlaggedExitStore.normalizeIP(ip) else { return [] }
        return model.runtimes.filter { rt in
            rt.id != sourceID
                && rt.mode == .fixedNode
                && rt.phase == .online
                && rt.displayedProbe.flatMap { FlaggedExitStore.normalizeIP($0.ip) } == normalized
        }
    }

    /// Flags `ip` as risky. If other running online environments share the same exit IP,
    /// prompts the user to optionally pause their network together; otherwise flags immediately.
    func requestFlagExitIP(_ ip: String, reason: FlaggedExitReason, from source: AccountRuntime, note: String? = nil) {
        guard !model.isQuitting, let normalized = FlaggedExitStore.normalizeIP(ip) else { return }
        let affected = otherOnlineFixedRuntimesSharingExitIP(normalized, excluding: source.id)
        if affected.isEmpty {
            commitFlagExitIP(ip: normalized, reason: reason, note: note, sourceEnvName: source.config.displayName,
                             affectedIDs: [], pauseAffected: false)
        } else {
            model.dialog = .flagExitIP(AppModel.FlagExitIPPrompt(
                ip: normalized,
                reason: reason,
                sourceEnvName: source.config.displayName,
                affectedIDs: affected.map(\.id),
                affectedNames: affected.map(\.config.displayName)
            ))
        }
    }

    @discardableResult
    func commitFlagExitIP(_ prompt: AppModel.FlagExitIPPrompt, pauseAffected: Bool) -> Int {
        commitFlagExitIP(
            ip: prompt.ip,
            reason: prompt.reason,
            note: nil,
            sourceEnvName: prompt.sourceEnvName,
            affectedIDs: prompt.affectedIDs,
            pauseAffected: pauseAffected
        )
    }

    @discardableResult
    func commitFlagExitIP(
        ip: String,
        reason: FlaggedExitReason,
        note: String? = nil,
        sourceEnvName: String? = nil,
        affectedIDs: [AccountID] = [],
        pauseAffected: Bool,
        at date: Date = Date()
    ) -> Int {
        guard !model.isQuitting else { return 0 }
        do {
            try model.store.ensureLayout()
            let record = try model.flaggedExits.flag(ip: ip, reason: reason, note: note, envName: sourceEnvName, at: date)
            model.flaggedExitRecords[record.ip] = record
            var pausedCount = 0
            if pauseAffected {
                for id in affectedIDs {
                    guard let rt = model.runtime(id),
                          rt.mode == .fixedNode,
                          rt.phase == .online,
                          rt.displayedProbe.flatMap({ FlaggedExitStore.normalizeIP($0.ip) }) == record.ip else {
                        continue
                    }
                    if rt.pauseNetworkForFlaggedExit(ip: record.ip, reason: reason) {
                        pausedCount += 1
                    }
                }
            }
            if pauseAffected, pausedCount > 0 {
                model.showToast("已标记出口 IP 为「\(reason.shortLabel)」，并暂停 \(pausedCount) 个同出口环境的联网")
            } else {
                model.showToast("已标记出口 IP 为「\(reason.shortLabel)」")
            }
            return pausedCount
        } catch {
            model.dialog = .error("保存出口风险标记失败：\(AccountErrorPresentation.message(error))")
            return 0
        }
    }

    func unflagExitIP(_ ip: String) {
        guard !model.isQuitting, let normalized = FlaggedExitStore.normalizeIP(ip) else { return }
        do {
            try model.store.ensureLayout()
            let removed = try model.flaggedExits.unflag(ip: normalized)
            model.flaggedExitRecords.removeValue(forKey: normalized)
            if removed {
                model.showToast("已清除出口 IP 风险标记")
            }
        } catch {
            model.dialog = .error("清除出口风险标记失败：\(AccountErrorPresentation.message(error))")
        }
    }
}
