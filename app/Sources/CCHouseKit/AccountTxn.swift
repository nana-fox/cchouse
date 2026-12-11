import CCHCore
import Foundation

/// A permit spans asynchronous VM work. The journal spans app instances and contains no credentials.
enum AccountTxn {
    enum Kind: String, Codable {
        case create, delete, bind, reset, restart, exportBackup, restore, configurePlugin, desktopApps

        var status: String {
            switch self {
            case .create: return "正在创建账号…"
            case .delete: return "正在删除账号…"
            case .bind: return "正在切换到代理…"
            case .reset: return "正在重置账号环境…"
            case .restart: return "正在重启账号环境…"
            case .exportBackup: return "正在导出备份…"
            case .restore: return "正在恢复登录态…"
            case .configurePlugin: return "正在更新扩展…"
            case .desktopApps: return "正在处理桌面应用…"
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
        let device: Int32
        let inode: UInt64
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
            case rollbackGeneration = "rollback_generation", settlement
        }
    }
}
