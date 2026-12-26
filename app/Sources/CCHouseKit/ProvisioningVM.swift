import CryptoKit
import Darwin
import Foundation
import Virtualization

enum ProvisioningError: LocalizedError {
    case unsafeConfiguration, invalidImage, invalidArchive, invalidStaging, invalidComponents
    case commandFailed(String, Int32), timedOut
    /// Virtualization.framework never confirmed a terminal state: the writable media may still be
    /// open, so callers must not recover, swap or delete it (see `MediaOccupancy`).
    case stopUnconfirmed

    var errorDescription: String? {
        switch self {
        case .unsafeConfiguration: return "装盘虚拟机设备配置不符合离线约束"
        case .invalidImage: return "Debian 镜像中的分区或启动文件无效"
        case .invalidArchive: return "Debian 镜像归档内容或磁盘大小无效"
        case .invalidStaging: return "暂存目录无效"
        case .invalidComponents: return "安装组件缺失或校验失败"
        case .commandFailed(let name, let status): return "\(name) 退出（状态 \(status)）"
        case .timedOut: return "离线装盘超时"
        case .stopUnconfirmed: return "装盘虚拟机未能确认停止，磁盘仍被占用，请重启 cchouse"
        }
    }
}

/// Each invocation owns its VM, delegate and console pipe until the machine is stopped and the pipe is drained.
/// A VM whose stop is never confirmed is handed, with this delegate, to `MediaOccupancy` instead.
@MainActor
final class ProvisioningVM: NSObject, VZVirtualMachineDelegate {
    private var stopped: Result<Void, Error>?
    private var starting = false
    static let browserTimeout: Duration = .seconds(60)
    static let systemTimeout: Duration = .seconds(600)

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated {
            stopped = .success(())
            MediaOccupancy.shared.refresh()
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MainActor.assumeIsolated {
            stopped = .failure(error)
            MediaOccupancy.shared.refresh()
        }
    }

    nonisolated static func assertOfflineIsolation(_ config: VZVirtualMachineConfiguration) throws {
        guard config.bootLoader is VZLinuxBootLoader, config.platform is VZGenericPlatformConfiguration,
              config.networkDevices.isEmpty, config.socketDevices.isEmpty, config.consoleDevices.isEmpty,
              config.graphicsDevices.isEmpty, config.keyboards.isEmpty, config.pointingDevices.isEmpty,
              config.audioDevices.isEmpty, config.memoryBalloonDevices.isEmpty, config.entropyDevices.isEmpty,
              config.storageDevices.count == 2,
              let disk = (config.storageDevices[0] as? VZVirtioBlockDeviceConfiguration)?
                .attachment as? VZDiskImageStorageDeviceAttachment,
              let seed = (config.storageDevices[1] as? VZVirtioBlockDeviceConfiguration)?
                .attachment as? VZDiskImageStorageDeviceAttachment,
              !disk.isReadOnly, disk.url.lastPathComponent == "disk.raw",
              seed.isReadOnly, seed.url.lastPathComponent == "seed.iso",
              config.directorySharingDevices.count == 1,
              let fs = config.directorySharingDevices[0] as? VZVirtioFileSystemDeviceConfiguration,
              fs.tag == "cchdeb", let share = fs.share as? VZSingleDirectoryShare,
              share.directory.isReadOnly,
              config.serialPorts.count == 1, let serial = config.serialPorts[0] as? VZVirtioConsoleDeviceSerialPortConfiguration,
              let output = serial.attachment as? VZFileHandleSerialPortAttachment,
              output.fileHandleForReading == nil, output.fileHandleForWriting != nil else {
            throw ProvisioningError.unsafeConfiguration
        }
        let staging = disk.url.deletingLastPathComponent().resolvingSymlinksInPath()
        guard seed.url.resolvingSymlinksInPath().path == staging.appendingPathComponent("seed.iso").path,
              share.directory.url.resolvingSymlinksInPath().path == staging.appendingPathComponent("cchdeb").path else {
            throw ProvisioningError.unsafeConfiguration
        }
        if #available(macOS 15, *), !config.usbControllers.isEmpty { throw ProvisioningError.unsafeConfiguration }
        #if compiler(>=6.4)
        if #available(macOS 27, *), !config.customVirtioDevices.isEmpty { throw ProvisioningError.unsafeConfiguration }
        #endif
    }

    nonisolated static func configuration(disk: URL, seed: URL, repository: URL, bootFiles: LinuxBootFiles,
                                          output: FileHandle) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = min(4, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        config.memorySize = 4 << 30
        config.platform = VZGenericPlatformConfiguration()
        let boot = VZLinuxBootLoader(kernelURL: bootFiles.kernel)
        boot.initialRamdiskURL = bootFiles.initrd
        let serialGetty = "serial-getty@" + "hvc0.service"
        boot.commandLine = "root=PARTUUID=\(bootFiles.partitionID.uuidString.lowercased()) ro console=hvc0 "
            + "systemd.mask=systemd-networkd-wait-online.service systemd.mask=\(serialGetty)"
        config.bootLoader = boot
        let writable = try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: false,
                                                               cachingMode: .cached, synchronizationMode: .fsync)
        let readOnly = try VZDiskImageStorageDeviceAttachment(url: seed, readOnly: true)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: writable),
                                 VZVirtioBlockDeviceConfiguration(attachment: readOnly)]
        let fs = VZVirtioFileSystemDeviceConfiguration(tag: "cchdeb")
        fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: repository, readOnly: true))
        config.directorySharingDevices = [fs]
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: output)
        config.serialPorts = [serial]
        return config
    }

    func run(disk: URL, seed: URL, repository: URL, bootFiles: LinuxBootFiles, media: [URL],
             onStep: @escaping @Sendable (String) -> Void) async throws -> ProvisioningResult {
        try Task.checkCancellation()
        let pipe = Pipe()
        let cfg = try Self.configuration(disk: disk, seed: seed, repository: repository,
                                         bootFiles: bootFiles, output: pipe.fileHandleForWriting)
        try Self.assertOfflineIsolation(cfg)
        return try await runOffline(cfg, pipe: pipe, media: media, permit: nil, onStep: onStep)
    }

    /// Caller validates the device set (seed + repository or single account disk).
    /// `media` lists every writable path this VM may hold; `permit` is the owning account operation.
    func runOffline(_ cfg: VZVirtualMachineConfiguration, pipe: Pipe, media: [URL], permit: AccountTxn.Permit?,
                    browser: Bool = false, onStep: @escaping @Sendable (String) -> Void) async throws -> ProvisioningResult {
        try Task.checkCancellation()
        try cfg.validate()
        let vm = VZVirtualMachine(configuration: cfg)
        vm.delegate = self
        let drain = SerialDrain()
        let serial = Task.detached {
            try await Self.readSerial(pipe.fileHandleForReading, drain: drain, onStep: onStep)
        }

        let outcome: Result<Void, Error>
        do {
            let clock = ContinuousClock()
            let deadline: ContinuousClock.Instant
            if browser {
                deadline = clock.now + Self.browserTimeout
                starting = true
                vm.start { result in
                    self.starting = false
                    if case .failure = result { self.stopped = result }
                    MediaOccupancy.shared.refresh()
                }
            } else {
                try await vm.start()
                deadline = clock.now + Self.systemTimeout
            }
            while stopped == nil {
                if clock.now >= deadline { throw ProvisioningError.timedOut }
                try await Task.sleep(for: .milliseconds(50))
            }
            outcome = stopped ?? .failure(ProvisioningError.timedOut)
        } catch {
            outcome = .failure(error)
        }

        // Cancellation must still wait for Virtualization.framework to release writable storage,
        // but stay bounded so a wedged VM cannot loop forever.
        let reachedTerminal = await Self.awaitStop(
            isTerminal: { !self.starting && (vm.state == .stopped || vm.state == .error) },
            canStop: { vm.canStop },
            stop: { try await vm.stop() }
        )
        if !reachedTerminal {
            // Keep the instance and its delegate alive past this frame: releasing them would not
            // release the disk, only the last proof that it is still in use.
            MediaOccupancy.shared.hold(instance: ObjectIdentifier(vm), media: media, permit: permit,
                                       retaining: [vm, self],
                                       isTerminal: { !self.starting && (vm.state == .stopped || vm.state == .error) })
        }
        try? pipe.fileHandleForWriting.close()
        drain.begin()
        let events = await serial.result
        // Report unstopped storage before Task cancellation so callers never treat a still-mounted
        // disk as cleanly released.
        guard reachedTerminal else { throw ProvisioningError.stopUnconfirmed }
        try Task.checkCancellation()
        try outcome.get()
        let cleanShutdown = if case .success? = stopped { true } else { false }
        return try events.get().result(didShutDownCleanly: cleanShutdown)
    }

    nonisolated static let stopTimeout: Duration = .seconds(10)

    private final class StopAttemptBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        private var settled = false

        func install(_ continuation: CheckedContinuation<Bool, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func finish(_ completed: Bool) {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                guard !settled else { return nil }
                settled = true
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(returning: completed)
        }
    }

    /// Bounded stop convergence: retries `stop()` until terminal state or `limit` elapses,
    /// racing each `stop()` invocation against the remaining deadline so a wedged callback cannot hang.
    @discardableResult
    static func awaitStop(limit: Duration = stopTimeout,
                          pollInterval: Duration = .milliseconds(50),
                          isTerminal: @MainActor () -> Bool,
                          canStop: @MainActor () -> Bool,
                          stop: @escaping @MainActor () async throws -> Void) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        func milliseconds(_ d: Duration) -> Int {
            max(1, Int(d.components.seconds * 1_000) + Int(d.components.attoseconds / 1_000_000_000_000_000))
        }
        while !isTerminal() {
            if clock.now >= deadline {
                NSLog("cchouse: ProvisioningVM stop timed out after \(limit); forcing cleanup")
                return false
            }
            if canStop() {
                let remaining = deadline - clock.now
                let remainingMs = milliseconds(remaining)
                let box = StopAttemptBox()
                let completedBeforeDeadline = await withCheckedContinuation { continuation in
                    box.install(continuation)
                    Task { @MainActor in
                        try? await stop()
                        box.finish(true)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(remainingMs)) {
                        box.finish(false)
                    }
                }
                if !completedBeforeDeadline {
                    NSLog("cchouse: ProvisioningVM stop() hung past \(limit); forcing cleanup")
                    return false
                }
            }
            if isTerminal() { return true }
            if clock.now >= deadline {
                NSLog("cchouse: ProvisioningVM stop timed out after \(limit); forcing cleanup")
                return false
            }
            let remaining = deadline - clock.now
            let step = min(pollInterval, max(remaining, .milliseconds(1)))
            let ms = milliseconds(step)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) { continuation.resume() }
            }
        }
        return true
    }

    private final class SerialDrain: @unchecked Sendable {
        private let lock = NSLock()
        private var deadline: ContinuousClock.Instant?

        func begin() { lock.withLock { deadline = .now + .seconds(5) } }
        var expired: Bool { lock.withLock { deadline.map { ContinuousClock.now >= $0 } ?? false } }
    }

    private nonisolated static func readSerial(_ handle: FileHandle, drain: SerialDrain,
                                               onStep: @escaping @Sendable (String) -> Void) async throws -> ProvisioningSerialEvents {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                defer { try? handle.close() }
                var events = ProvisioningSerialEvents()
                var buffer = [UInt8](repeating: 0, count: 16 << 10)
                var line = [UInt8]()
                var overlong = false
                var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                while true {
                    if drain.expired {
                        continuation.resume(throwing: ProvisioningError.timedOut)
                        return
                    }
                    let ready = poll(&descriptor, 1, 100)
                    if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                    guard ready > 0 else {
                        continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                        return
                    }
                    let count = read(handle.fileDescriptor, &buffer, buffer.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count >= 0 else {
                        continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                        return
                    }
                    if count == 0 { break }
                    for byte in buffer.prefix(count) {
                        if byte == 10 {
                            if !overlong, let step = events.consume(String(decoding: line, as: UTF8.self)) {
                                onStep(step)
                            }
                            line.removeAll(keepingCapacity: true)
                            overlong = false
                        } else if line.count < 4096 {
                            line.append(byte)
                        } else {
                            overlong = true
                        }
                    }
                }
                // A partial final line does not count as a protocol event.
                continuation.resume(returning: events)
            }
        }
    }
}

struct ProvisioningSerialEvents {
    private var completed = false
    private var failed = false
    private var exitCode: Int32?
    private var sawExit = false

    mutating func consume(_ raw: String) -> String? {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "CCH-PROVISIONED", !sawExit { completed = true }
        if line.hasPrefix("CCH-PROVISION-FAILED") { failed = true }
        if line.hasPrefix("CCH-SCRIPT-EXIT ") {
            if sawExit { failed = true }
            sawExit = true
            exitCode = Int32(line.dropFirst("CCH-SCRIPT-EXIT ".count))
        }
        if line.hasPrefix("CCH-STEP ") { return String(line.dropFirst("CCH-STEP ".count)) }
        return nil
    }

    func result(didShutDownCleanly: Bool) -> ProvisioningResult {
        .init(sawCompletionMarker: completed, scriptExitCode: failed ? nil : exitCode,
              didShutDownCleanly: didShutDownCleanly)
    }
}

struct LinuxBootFiles: Sendable {
    let partitionID: UUID
    let kernel: URL
    let initrd: URL

    /// Read the stopped disk without mounting it or starting a second VM.
    /// The guest checks dpkg again after boot (including any journal replay).
    static func browserVersion(on disk: URL) async throws -> String? {
        try AccountUpgrade.installedPair(browserDatabase(on: disk).status)
    }

    // Only needed after a deterministic refusal. Ordinary boots change disk
    // timestamps and file access times even if the blocker hasn't changed.
    static func browserCondition(on disk: URL, inode: UInt32?) throws -> Data {
        let (fs, status) = try browserDatabase(on: disk)
        var hash = SHA256()
        hash.update(data: status)
        if let inode, let stamp = try? fs.changeStamp(inode) { hash.update(data: stamp) }
        return Data(hash.finalize())
    }

    private static func browserDatabase(on disk: URL) throws -> (fs: Ext4BootReader, status: Data) {
        let image = try DiskImageReader(disk)
        let fs = try Ext4BootReader(image: image, partition: image.rootPartition())
        var directory: UInt32 = 2
        for name in ["var", "lib", "dpkg"] {
            guard let child = try fs.entries(of: directory)[name] else { throw ProvisioningError.invalidImage }
            directory = child
        }
        let db = try fs.entries(of: directory)
        guard let status = db["status"], let updates = db["updates"],
              try fs.entries(of: updates).keys.allSatisfy({ $0 == "." || $0 == ".." }) else {
            throw ProvisioningError.invalidImage
        }
        return (fs, try fs.packageStatus(status))
    }

    static func extract(from disk: URL, to directory: URL) throws -> Self {
        let image = try DiskImageReader(disk)
        let partition = try image.rootPartition()
        let fs = try Ext4BootReader(image: image, partition: partition)
        let root = try fs.entries(of: 2)
        guard let boot = root["boot"] else { throw ProvisioningError.invalidImage }
        let files = try fs.entries(of: boot)
        // The pinned cloud image ships one matching, versioned pair. Reject ambiguity rather than
        // guessing Linux version order or following symlinks.
        let versions = files.keys.compactMap { name -> String? in
            guard name.hasPrefix("vmlinuz-") else { return nil }
            let version = String(name.dropFirst("vmlinuz-".count))
            return files["initrd.img-" + version] != nil ? version : nil
        }
        guard versions.count == 1, let version = versions.first,
              let kernel = files["vmlinuz-" + version], let initrd = files["initrd.img-" + version] else {
            throw ProvisioningError.invalidImage
        }
        let kernelURL = directory.appendingPathComponent("vmlinuz")
        let initrdURL = directory.appendingPathComponent("initrd.img")
        try fs.extractFile(kernel, to: kernelURL)
        try fs.extractFile(initrd, to: initrdURL)
        return Self(partitionID: partition.uuid, kernel: kernelURL, initrd: initrdURL)
    }
}

private struct GPTPartition {
    let start: UInt64
    let length: UInt64
    let uuid: UUID
}

private final class DiskImageReader {
    let handle: FileHandle
    let length: UInt64

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ProvisioningError.invalidImage }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= 1024 else {
            close(fd)
            throw ProvisioningError.invalidImage
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        length = UInt64(st.st_size)
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        try Task.checkCancellation()
        guard offset <= length, UInt64(count) <= length - offset else { throw ProvisioningError.invalidImage }
        try handle.seek(toOffset: offset)
        guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
            throw ProvisioningError.invalidImage
        }
        return bytes
    }

    func rootPartition() throws -> GPTPartition {
        let header = try read(at: 512, count: 512)
        let headerSize = Int(header.u32(12))
        let entryLBA = header.u64(72)
        let count = Int(header.u32(80)), width = Int(header.u32(84))
        guard header.prefix(8) == Data("EFI PART".utf8), header.u32(8) == 0x10000,
              (92...512).contains(headerSize), header.u64(24) == 1,
              (1...256).contains(count), (128...512).contains(width), width % 8 == 0,
              entryLBA >= 2, entryLBA <= length / 512 else { throw ProvisioningError.invalidImage }
        var checked = Data(header.prefix(headerSize))
        checked.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        let table = try read(at: entryLBA * 512, count: count * width)
        guard checked.crc32 == header.u32(16), table.crc32 == header.u32(88) else {
            throw ProvisioningError.invalidImage
        }

        // Debian's ARM64 root type and the generic Linux filesystem data type.
        let rootTypes = ["B921B045-1DF0-41C3-AF44-4C6F280D3FAE", "0FC63DAF-8483-4772-8E79-3D69D8477DE4"]
        var root: GPTPartition?
        for offset in stride(from: 0, to: table.count, by: width) where rootTypes.contains(table.gptUUID(offset).uuidString) {
            let first = table.u64(offset + 32), last = table.u64(offset + 40)
            let id = table.gptUUID(offset + 16)
            guard root == nil, first >= header.u64(40), last <= header.u64(48), first <= last,
                  last < length / 512, id.uuidString != "00000000-0000-0000-0000-000000000000" else {
                throw ProvisioningError.invalidImage
            }
            root = .init(start: first * 512, length: (last - first + 1) * 512, uuid: id)
        }
        guard let root else { throw ProvisioningError.invalidImage }
        return root
    }
}

/// The pinned Debian image uses extents, a single ext4 partition and ordinary boot directory entries.
private struct Ext4BootReader {
    let image: DiskImageReader
    let partition: GPTPartition
    let blockSize: Int, inodeSize: Int, descSize: Int, inodesPerGroup: UInt64, inodeCount: UInt32
    let blockCount: UInt64

    init(image: DiskImageReader, partition: GPTPartition) throws {
        self.image = image
        self.partition = partition
        guard partition.length >= 2048 else { throw ProvisioningError.invalidImage }
        let sb = try image.read(at: partition.start + 1024, count: 1024)
        let logSize = sb.u32(24), features = sb.u32(96)
        // Extents, filetype, 64-bit, flex_bg and metadata checksum seed. Reject layouts such as
        // meta_bg, inline data or external journal that this small reader cannot interpret.
        guard sb.u16(56) == 0xef53, logSize <= 6, features & 0x40 != 0, features & ~0x22c6 == 0 else {
            throw ProvisioningError.invalidImage
        }
        blockSize = 1024 << Int(logSize)
        inodeSize = Int(sb.u16(88))
        descSize = features & 0x80 == 0 ? 32 : Int(sb.u16(254))
        inodesPerGroup = UInt64(sb.u32(40))
        inodeCount = sb.u32(0)
        blockCount = UInt64(sb.u32(4)) | (features & 0x80 == 0 ? 0 : UInt64(sb.u32(336)) << 32)
        guard inodeSize >= 128, inodeSize <= blockSize, inodeSize.nonzeroBitCount == 1,
              descSize == 32 || descSize == 64, inodesPerGroup > 0,
              blockCount > 0, blockCount <= partition.length / UInt64(blockSize) else {
            throw ProvisioningError.invalidImage
        }
    }

    private func read(_ offset: UInt64, _ count: Int) throws -> Data {
        let limit = blockCount * UInt64(blockSize)
        guard offset <= limit, UInt64(count) <= limit - offset else { throw ProvisioningError.invalidImage }
        return try image.read(at: partition.start + offset, count: count)
    }

    private func inode(_ number: UInt32) throws -> Data {
        guard (1...max(1, inodeCount)).contains(number), inodeCount > 0 else { throw ProvisioningError.invalidImage }
        let index = UInt64(number - 1)
        let descriptorTable = UInt64(blockSize == 1024 ? 2048 : blockSize)
        let descriptor = try read(descriptorTable + index / inodesPerGroup * UInt64(descSize), descSize)
        let table = UInt64(descriptor.u32(8)) | (descSize == 64 ? UInt64(descriptor.u32(40)) << 32 : 0)
        guard table > 0, table < blockCount else { throw ProvisioningError.invalidImage }
        let start = table * UInt64(blockSize)
        let offset = index % inodesPerGroup * UInt64(inodeSize)
        guard offset < blockCount * UInt64(blockSize) - start else { throw ProvisioningError.invalidImage }
        return try read(start + offset, inodeSize)
    }

    private func data(_ node: Data, type: UInt16, limit: Int, write: (Data) throws -> Void) throws {
        let size = UInt64(node.u32(4)) | UInt64(node.u32(108)) << 32
        guard node.u16(0) & 0xf000 == type, node.u32(32) & 0x80000 != 0,
              size > 0, size <= UInt64(limit) else { throw ProvisioningError.invalidImage }
        var remaining = Int(size)
        var logicalBlock: UInt64 = 0

        func visit(_ bytes: Data, depth: Int) throws {
            let count = Int(bytes.u16(2))
            guard bytes.u16(0) == 0xf30a, Int(bytes.u16(6)) == depth, depth >= 0, depth <= 3,
                  count > 0, count <= Int(bytes.u16(4)), count <= (bytes.count - 12) / 12 else {
                throw ProvisioningError.invalidImage
            }
            for index in 0..<count where remaining > 0 {
                let offset = 12 + index * 12
                guard UInt64(bytes.u32(offset)) == logicalBlock else { throw ProvisioningError.invalidImage }
                if depth > 0 {
                    let child = UInt64(bytes.u32(offset + 4)) | UInt64(bytes.u16(offset + 8)) << 32
                    guard child > 0, child < blockCount else { throw ProvisioningError.invalidImage }
                    try visit(read(child * UInt64(blockSize), blockSize), depth: depth - 1)
                } else {
                    let length = Int(bytes.u16(offset + 4))
                    let block = UInt64(bytes.u32(offset + 8)) | UInt64(bytes.u16(offset + 6)) << 32
                    guard (1...32768).contains(length), block > 0, block < blockCount,
                          UInt64(length) <= blockCount - block else { throw ProvisioningError.invalidImage }
                    var extentRemaining = min(remaining, length * blockSize)
                    var position = block * UInt64(blockSize)
                    while extentRemaining > 0 {
                        let amount = min(extentRemaining, 1 << 20)
                        try write(read(position, amount))
                        position += UInt64(amount)
                        remaining -= amount
                        extentRemaining -= amount
                    }
                    logicalBlock += UInt64(length)
                }
            }
        }
        let root = node.subdata(in: 40..<100)
        try visit(root, depth: Int(root.u16(6)))
        guard remaining == 0 else { throw ProvisioningError.invalidImage }
    }

    func entries(of number: UInt32) throws -> [String: UInt32] {
        var bytes = Data()
        try data(inode(number), type: 0x4000, limit: 1 << 20) { bytes.append($0) }
        var entries: [String: UInt32] = [:]
        var offset = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else { throw ProvisioningError.invalidImage }
            let number = bytes.u32(offset)
            let length = Int(bytes.u16(offset + 4)), nameLength = Int(bytes[offset + 6])
            guard length >= 8, length % 4 == 0, length <= bytes.count - offset,
                  length <= blockSize - offset % blockSize, nameLength <= length - 8 else {
                throw ProvisioningError.invalidImage
            }
            if number != 0, let name = String(bytes: bytes[(offset + 8)..<(offset + 8 + nameLength)], encoding: .utf8) {
                guard entries.updateValue(number, forKey: name) == nil else { throw ProvisioningError.invalidImage }
            }
            offset += length
        }
        return entries
    }

    func changeStamp(_ number: UInt32) throws -> Data {
        let node = try inode(number)
        // ext4 ctime, mtime, deletion time, inode generation and extra ctime.
        var stamp = node.subdata(in: 12..<24) + node.subdata(in: 100..<104)
        if node.count >= 136, node.u16(128) >= 8 { stamp.append(node[132..<136]) }
        return stamp
    }

    func packageStatus(_ number: UInt32) throws -> Data {
        var bytes = Data()
        try data(inode(number), type: 0x8000, limit: 16 << 20) { bytes.append($0) }
        return bytes
    }

    func extractFile(_ number: UInt32, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        try data(inode(number), type: 0x8000, limit: 256 << 20) { try output.write(contentsOf: $0) }
    }
}

private extension Data {
    func u16(_ i: Int) -> UInt16 { withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt16.self)) } }
    func u32(_ i: Int) -> UInt32 { withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self)) } }
    func u64(_ i: Int) -> UInt64 { withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt64.self)) } }

    func gptUUID(_ i: Int) -> UUID {
        UUID(uuid: (self[i+3], self[i+2], self[i+1], self[i], self[i+5], self[i+4], self[i+7], self[i+6],
                    self[i+8], self[i+9], self[i+10], self[i+11], self[i+12], self[i+13], self[i+14], self[i+15]))
    }

    var crc32: UInt32 {
        var crc: UInt32 = .max
        for byte in self {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
        }
        return ~crc
    }
}
