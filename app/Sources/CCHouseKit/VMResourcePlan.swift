import CCHCore
import Darwin
import Foundation
import Virtualization

/// Purpose of a single VM boot, used to compute runtime CPU and memory without rewriting `config.json`.
enum VMBootPurpose: Equatable, Sendable {
    case standard
    case desktopApp
}

/// Host macOS memory pressure state.
enum HostMemoryPressureLevel: Equatable, Sendable {
    case normal
    case warning
    case critical
}

/// Observes host macOS memory pressure via DispatchSource and live sysctl.
final class HostMemoryPressureMonitor: @unchecked Sendable {
    static let shared = HostMemoryPressureMonitor()

    private let lock = NSLock()
    private var observed: HostMemoryPressureLevel = .normal
    private let source: DispatchSourceMemoryPressure

    private init() {
        let queue = DispatchQueue(label: "cchouse.host.memory-pressure", qos: .utility)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        self.source = source
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let data = source.data
            let level: HostMemoryPressureLevel
            if data.contains(.critical) {
                level = .critical
            } else if data.contains(.warning) {
                level = .warning
            } else {
                level = .normal
            }
            self.lock.withLock { self.observed = level }
        }
        source.resume()
    }

    deinit {
        source.cancel()
    }

    var currentLevel: HostMemoryPressureLevel {
        if let live = Self.liveSysctlLevel() { return live }
        return lock.withLock { observed }
    }

    /// Reads XNU's `kern.memorystatus_vm_pressure_level` (1 = normal, 2 = warning, 4 = critical).
    static func liveSysctlLevel() -> HostMemoryPressureLevel? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return nil
        }
        switch level {
        case 4: return .critical
        case 2: return .warning
        case 1: return .normal
        default: return nil
        }
    }
}

/// Pre-boot resource validation and host memory pressure errors.
enum VMResourceError: LocalizedError, Equatable, CustomStringConvertible {
    case invalidConfig
    case cpuOutOfBounds(requested: Int, min: Int, max: Int)
    case memoryOutOfBounds(requestedMiB: Int, minMiB: UInt64, maxMiB: UInt64)
    case criticalMemoryPressure
    case restartRequiredForDesktop

    var description: String {
        switch self {
        case .invalidConfig:
            return "无法启动环境：环境配置中的处理器或内存数值无效。"
        case .cpuOutOfBounds(let requested, let min, let max):
            return "无法启动环境：所需处理器核心数（\(requested) 核）超出这台 Mac 支持的范围（\(min)–\(max) 核）。"
        case .memoryOutOfBounds(let requestedMiB, let minMiB, let maxMiB):
            return "无法启动环境：所需内存（\(Self.formatMemory(UInt64(requestedMiB)))）超出这台 Mac 支持的范围（\(Self.formatMemory(minMiB))–\(Self.formatMemory(maxMiB))）。"
        case .criticalMemoryPressure:
            return "这台 Mac 当前内存压力过高，已暂缓启动环境，请先关闭部分应用或环境后再试。"
        case .restartRequiredForDesktop:
            return "需要重启此环境以增加内存，请先保存工作。"
        }
    }

    var errorDescription: String? { description }

    private static func formatMemory(_ mib: UInt64) -> String {
        if mib >= 1024, mib % 1024 == 0 {
            return "\(mib / 1024) GB"
        }
        return "\(mib) MB"
    }
}

/// Resolved CPU and memory allocation for a single VM boot.
struct VMResourcePlan: Equatable, Sendable {
    static let standardCPUs = 2
    static let standardMemoryMiB = 3072
    static let desktopCPUs = 4
    static let desktopMemoryMiB = 6144

    let cpus: Int
    let memoryMiB: Int

    var memoryBytes: UInt64 { UInt64(memoryMiB) * 1024 * 1024 }

    struct FrameworkLimits: Equatable, Sendable {
        let minCPUCount: Int
        let maxCPUCount: Int
        let minMemoryBytes: UInt64
        let maxMemoryBytes: UInt64

        static var current: FrameworkLimits {
            FrameworkLimits(
                minCPUCount: VZVirtualMachineConfiguration.minimumAllowedCPUCount,
                maxCPUCount: VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                minMemoryBytes: VZVirtualMachineConfiguration.minimumAllowedMemorySize,
                maxMemoryBytes: VZVirtualMachineConfiguration.maximumAllowedMemorySize
            )
        }
    }

    func satisfies(_ purpose: VMBootPurpose) -> Bool {
        switch purpose {
        case .standard:
            return cpus >= Self.standardCPUs && memoryMiB >= Self.standardMemoryMiB
        case .desktopApp:
            return cpus >= Self.desktopCPUs && memoryMiB >= Self.desktopMemoryMiB
        }
    }

    /// Computes whether this boot should use desktop resources based on explicit request and disk registration.
    static func effectivePurpose(requested: VMBootPurpose,
                                 desktopMaintenance: Bool,
                                 bootNetworkOverride: NetworkMode?,
                                 registration: DesktopAppRegistration?,
                                 disk: DesktopDiskIdentity?) -> VMBootPurpose {
        if desktopMaintenance || bootNetworkOverride != nil {
            return .standard
        }
        if let registration, registration.disk != disk { return .standard }
        if requested == .desktopApp {
            return .desktopApp
        }
        if let registration, let disk, registration.disk == disk, registration.requiresDesktopResources {
            return .desktopApp
        }
        return .standard
    }

    /// Resolves the boot plan: fixed targets by purpose, preserving any higher legacy config values,
    /// and validating against Virtualization.framework limits without silent down-clamping.
    static func resolve(config: AccountConfig,
                        purpose: VMBootPurpose,
                        limits: FrameworkLimits = .current) throws -> VMResourcePlan {
        guard config.cpus > 0, config.memoryMiB > 0 else {
            throw VMResourceError.invalidConfig
        }
        let targetCPUs = purpose == .desktopApp ? desktopCPUs : standardCPUs
        let targetMemoryMiB = purpose == .desktopApp ? desktopMemoryMiB : standardMemoryMiB

        let cpus = max(targetCPUs, config.cpus)
        let memoryMiB = max(targetMemoryMiB, config.memoryMiB)

        guard let memoryMiBU64 = UInt64(exactly: memoryMiB) else {
            throw VMResourceError.invalidConfig
        }
        let (memoryBytes, overflow) = memoryMiBU64.multipliedReportingOverflow(by: 1024 * 1024)
        guard !overflow else {
            throw VMResourceError.invalidConfig
        }

        guard cpus >= limits.minCPUCount, cpus <= limits.maxCPUCount else {
            throw VMResourceError.cpuOutOfBounds(requested: cpus, min: limits.minCPUCount, max: limits.maxCPUCount)
        }
        guard memoryBytes >= limits.minMemoryBytes, memoryBytes <= limits.maxMemoryBytes else {
            let minMiB = (limits.minMemoryBytes + (1024 * 1024 - 1)) / (1024 * 1024)
            let maxMiB = limits.maxMemoryBytes / (1024 * 1024)
            throw VMResourceError.memoryOutOfBounds(requestedMiB: memoryMiB, minMiB: minMiB, maxMiB: maxMiB)
        }

        return VMResourcePlan(cpus: cpus, memoryMiB: memoryMiB)
    }
}
