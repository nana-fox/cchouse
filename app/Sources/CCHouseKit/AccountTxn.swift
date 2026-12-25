import CCHCore
import Foundation

/// A permit spans asynchronous VM work. The journal spans app instances and contains no credentials.
enum AccountTxn {
    enum Kind: String, Codable {
        case create, delete, bind, reset, restart, exportBackup, restore, configurePlugin, desktopApps

        var relaunchActivityDescription: String {
            switch self {
            case .create: return "创建环境"
            case .delete: return "删除环境"
            case .bind: return "绑定网络"
            case .reset: return "重置环境"
            case .restart: return "重启环境"
            case .exportBackup: return "导出备份"
            case .restore: return "恢复备份"
            case .configurePlugin: return "配置扩展"
            case .desktopApps: return "处理桌面应用"
            }
        }
    }

    struct Permit: Equatable {
        let account: AccountID
        let kind: Kind
        let id = UUID()
    }

    enum State: Equatable {
        case absent, idle
        case operating(Permit)
        case recovering(UUID)
        case blocked(Kind?)
    }

    enum Phase: String, Codable { case preparing, prepared, commit, rollback, cleanup }

    struct MediaIdentity: Codable, Equatable {
        var device: Int32
        let inode: UInt64
        /// Absent in journals written by earlier releases.
        var volume: UUID?

        /// See `DesktopDiskIdentity.rebased(onto:)`.
        func rebased(onto live: Self) -> Self {
            var result = self
            if let volume {
                if volume == live.volume { result.device = live.device }
            } else if device == live.device {
                result.volume = live.volume
            }
            return result
        }
    }

    struct Settlement: Codable {
        let committed: Bool
        let generation: UInt64
        let disk: MediaIdentity
        let efi: MediaIdentity?
    }

    struct RecoveryOwner: Codable, Equatable {
        let account: AccountID
        let operation: UUID

        enum CodingKeys: String, CodingKey {
            case account = "account_id", operation = "op_id"
        }
    }

    struct Upgrade: Codable {
        var original: DesktopDiskIdentity
        var backup: DesktopDiskIdentity
        var registration: DesktopAppRegistration?
        /// Holds both disks: the backup is a clone and the two are swapped by rename. Absent in journals
        /// written by earlier releases, which settle only under the original device number.
        let volume: UUID?

        func rebased(onto live: DesktopDiskIdentity) -> Self {
            func current(_ stored: DesktopDiskIdentity) -> DesktopDiskIdentity {
                var stored = stored
                stored.volume = volume
                return stored.rebased(onto: live)
            }
            var result = self
            result.original = current(original)
            result.backup = current(backup)
            if let registration { result.registration?.disk = current(registration.disk) }
            return result
        }
    }

    struct BrowserUpdate: Codable, Equatable {
        let source: String
        let target: String

        // Keep historical pairs readable for interrupted updates across app releases.
        var supported: Bool {
            switch (source, target) {
            case ("156.0.8078.114-1~deb13u1", "156.0.8078.159-1~deb13u1"),
                 ("156.0.8078.149-1~deb13u1", "156.0.8078.159-1~deb13u1"):
                return true
            default: return false
            }
        }
    }

    enum UpgradePlan: Equatable {
        case system(String)
        case browser(BrowserUpdate)
    }

    struct Journal: Codable {
        var version = 1
        let account: AccountID
        let id: UUID
        let kind: Kind
        var phase = Phase.preparing
        let before: Data?
        let target: Data?
        let artifacts: Artifacts
        var rollbackGeneration: UInt64? = nil
        var settlement: Settlement? = nil
        var upgrade: Upgrade? = nil
        var browser: BrowserUpdate? = nil

        struct Artifacts: Codable {
            let hadEFI: Bool?
            let credential: UUID?
            var pluginInstance: UUID? = nil

            enum CodingKeys: String, CodingKey {
                case hadEFI = "had_efi", credential
                case pluginInstance = "plugin_instance"
            }
        }

        enum CodingKeys: String, CodingKey {
            case version, account = "account_id", id = "op_id", kind, phase, before, target, artifacts
            case rollbackGeneration = "rollback_generation", settlement, upgrade, browser
        }
    }
}
