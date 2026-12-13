import CCHCore
import Foundation

enum ComponentDownloadStage: Equatable, Sendable {
    case checkingCache
    case downloading
    case verifying
}

struct ComponentDownloadProgress: Equatable, Sendable {
    let stage: ComponentDownloadStage
    /// Fixed byte budget for this preparation, including components already verified in the cache.
    let totalBytes: UInt64
    let completedBytes: UInt64
    let bytesPerSecond: Double
    let isSwitchingSource: Bool
    /// False while the source is confirming how much of a partial download can be reused.
    let isResumeProgressConfirmed: Bool
}

struct PreparedSystemComponents: Equatable, Sendable {
    let debianImage: URL
    let packagesIndex: URL
    /// Verified cache files keyed by the exact filenames in the manifest.
    let debPackages: [String: URL]
}

enum PreparedClaudeComponent: Equatable, Sendable {
    case zst(URL)
    case raw(URL)
}

protocol ComponentDownloaderProtocol: Sendable {
    /// Returns only SHA-256 verified files. Keep resumable partials only for files over 20 MB
    /// (20,000,000 bytes), under downloads/part; retry smaller components from the beginning.
    func prepareSystemComponents(
        _ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
    ) async throws -> PreparedSystemComponents

    /// Cache-only when paused. Return false if the verified delta is incomplete.
    func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool

    /// May run concurrently with system preparation and provisioning; returns a verified artifact.
    /// The same partial-download size threshold applies.
    func prepareClaudeCode(
        _ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
    ) async throws -> PreparedClaudeComponent

    /// Call after committing the system disk. Keep manifest references and files in active use.
    func garbageCollect(retaining manifest: RuntimeManifest) async throws
}

enum ProvisioningStage: Equatable, Sendable {
    case extractingImage
    case creatingSeed
    case installingPackages
    case shuttingDown
    /// Provisioning VM has stopped and released; only hashing and staging remain.
    case verifying
}

struct ProvisioningProgress: Equatable, Sendable {
    let stage: ProvisioningStage
    /// Determinate fraction for the whole installation, in 0...1.
    let fractionCompleted: Double
}

struct ProvisioningResult: Equatable, Sendable {
    /// The serial stream contained the full CCH-PROVISIONED marker for this invocation.
    let sawCompletionMarker: Bool
    let scriptExitCode: Int32?
    let didShutDownCleanly: Bool

    var succeeded: Bool { sawCompletionMarker && scriptExitCode == 0 && didShutDownCleanly }
}

protocol LocalProvisionerProtocol: Sendable {
    /// Installs into run/base-staging-<uuid> using a temporary VM with zero network, socket or console
    /// devices. The caller publishes staging only on success. Stop the VM and child processes before
    /// returning or throwing so the caller can safely remove staging after failure or cancellation.
    func provision(
        _ components: PreparedSystemComponents,
        stagingDir: URL,
        guestBinDir: URL,
        progress: @escaping @Sendable (ProvisioningProgress) -> Void
    ) async throws -> ProvisioningResult
}

protocol GuestBinProviding: Sendable {
    /// Extracts signed Resources/guest/ and verifies SHA-256 before returning the private
    /// guest-bin/<sha>/ directory for a read-only cchbin mount.
    func prepareGuestBin() async throws -> URL
}
