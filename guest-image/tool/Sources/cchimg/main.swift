import Darwin
import Foundation
import Virtualization

// cchimg provision --disk D --efi E --seed S.iso --serial-log L [--timeout 2400] [--cpus 4] [--mem-mib 4096]
//   Boots the cloud image with a builder-only NAT NIC + NoCloud seed; succeeds when the guest prints
//   CCH-PROVISIONED on hvc0 and powers off. (cchouse.app itself never has NAT.)
// cchimg soak --disk D --efi E --serial-log L --write-secs N --kill-after M [--tag T]
//   Boots a clone with an isolated NIC, runs a fsync'd write workload through cch-guestd's PTY (vsock 1025),
//   force-stops the VM mid-write, boots again and verifies every fsync-acknowledged file plus the kernel log.

setvbuf(stdout, nil, _IOLBF, 0)

struct Args {
    var map: [String: String] = [:]
    init(_ a: [String]) {
        var i = 0
        while i < a.count {
            if a[i].hasPrefix("--"), i + 1 < a.count { map[String(a[i].dropFirst(2))] = a[i + 1]; i += 2 } else { i += 1 }
        }
    }
    func req(_ k: String) -> String { guard let v = map[k] else { die("missing --\(k)") }; return v }
    func int(_ k: String, _ d: Int) -> Int { map[k].flatMap(Int.init) ?? d }
}

func die(_ m: String) -> Never { FileHandle.standardError.write(Data("cchimg: \(m)\n".utf8)); exit(2) }
func log(_ m: String) { print("[\(ISO8601DateFormatter().string(from: Date()))] \(m)") }

final class SerialTap {
    let url: URL
    private let fh: FileHandle
    private var buf = ""
    private let lock = NSLock()
    private let pipe = Pipe() // retained for the VM's lifetime (a dropped Pipe silently loses the console)
    var onLine: ((String) -> Void)?

    init(url: URL) throws {
        self.url = url
        FileManager.default.createFile(atPath: url.path, contents: nil)
        fh = try FileHandle(forWritingTo: url)
        fh.seekToEndOfFile()
    }

    /// Pipe whose read end is tee'd into the log file and scanned line by line.
    func attachment() -> VZFileHandleSerialPortAttachment {
        let p = pipe
        p.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.fh.write(d)
            let s = String(decoding: d, as: UTF8.self)
            var lines: [String] = []
            self.lock.lock()
            self.buf += s
            while let r = self.buf.range(of: "\n") {
                lines.append(String(self.buf[..<r.lowerBound])); self.buf.removeSubrange(..<r.upperBound)
            }
            self.lock.unlock()
            for l in lines { self.onLine?(l) }
        }
        return VZFileHandleSerialPortAttachment(fileHandleForReading: FileHandle(forReadingAtPath: "/dev/null")!,
                                                fileHandleForWriting: p.fileHandleForWriting)
    }
}

func baseConfig(disk: String, efi: String, createEFI: Bool, cpus: Int, memMiB: Int, serial: SerialTap) throws -> VZVirtualMachineConfiguration {
    let c = VZVirtualMachineConfiguration()
    c.cpuCount = cpus
    c.memorySize = UInt64(memMiB) * 1024 * 1024
    c.platform = VZGenericPlatformConfiguration()
    let boot = VZEFIBootLoader()
    let efiURL = URL(fileURLWithPath: efi)
    boot.variableStore = createEFI && !FileManager.default.fileExists(atPath: efi)
        ? try VZEFIVariableStore(creatingVariableStoreAt: efiURL)
        : VZEFIVariableStore(url: efiURL)
    c.bootLoader = boot
    // Same disk semantics as cchouse.app (M0: .cached + .fsync).
    let att = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: disk), readOnly: false,
                                                     cachingMode: .cached, synchronizationMode: .fsync)
    c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: att)]
    let con = VZVirtioConsoleDeviceSerialPortConfiguration()
    con.attachment = serial.attachment()
    c.serialPorts = [con]
    c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    c.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    c.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    return c
}

final class Delegate: NSObject, VZVirtualMachineDelegate {
    var stopped: ((Error?) -> Void)?
    func guestDidStop(_ vm: VZVirtualMachine) { stopped?(nil) }
    func virtualMachine(_ vm: VZVirtualMachine, didStopWithError error: Error) { stopped?(error) }
}

// MARK: provision

func provision(_ a: Args) {
    let serial = try! SerialTap(url: URL(fileURLWithPath: a.req("serial-log")))
    let cfg: VZVirtualMachineConfiguration
    do {
        cfg = try baseConfig(disk: a.req("disk"), efi: a.req("efi"), createEFI: true,
                             cpus: a.int("cpus", 4), memMiB: a.int("mem-mib", 4096), serial: serial)
        let seed = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: a.req("seed")), readOnly: true)
        cfg.storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: seed))
        let nic = VZVirtioNetworkDeviceConfiguration()
        nic.attachment = VZNATNetworkDeviceAttachment() // builder only: apt + Claude Code installer
        nic.macAddress = VZMACAddress.randomLocallyAdministered()
        cfg.networkDevices = [nic]
        try cfg.validate()
    } catch { die("config: \(error)") }

    var ok = false, failed: String?
    serial.onLine = { l in
        if l.contains("CCH-PROVISIONED") { ok = true; log("guest: provisioned") }
        if let r = l.range(of: "CCH-PROVISION-FAILED") { failed = String(l[r.lowerBound...]); log("guest: \(l)") }
        if l.contains("CCH-STEP") { log("guest: \(l.trimmingCharacters(in: .whitespaces))") }
    }
    let vm = VZVirtualMachine(configuration: cfg)
    let d = Delegate()
    vm.delegate = d
    d.stopped = { err in
        if let err { log("vm error: \(err)") }
        // The console pipe may still hold the last lines when guestDidStop fires: decide from the log file.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let text = (try? String(contentsOf: serial.url, encoding: .utf8)) ?? ""
            if (ok || text.contains("CCH-PROVISIONED")) && failed == nil && !text.contains("CCH-PROVISION-FAILED") {
                log("provision ok"); exit(0)
            }
            log("provision FAILED \(failed ?? "(no CCH-PROVISIONED marker; see \(serial.url.path))")"); exit(1)
        }
    }
    vm.start { r in if case .failure(let e) = r { die("start: \(e)") }; log("booting (provision)…") }
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(a.int("timeout", 2400))) {
        log("provision timeout"); exit(1)
    }
    dispatchMain()
}

// MARK: soak

/// PTY frame client over vsock 1025 (guest-vsock.md §3).
func runInGuest(_ vm: VZVirtualMachine, cmd: [String], timeout: TimeInterval, output: @escaping (Data) -> Void,
                done: @escaping (Result<Int, Error>) -> Void) {
    guard let dev = vm.socketDevices.first as? VZVirtioSocketDevice else { return done(.failure(NSError(domain: "vsock", code: 1))) }
    let deadline = Date().addingTimeInterval(timeout)
    func attempt() {
        dev.connect(toPort: 1025) { r in
            switch r {
            case .failure(let e):
                if Date() < deadline { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { attempt() } } else { done(.failure(e)) }
            case .success(let conn):
                let open = try! JSONSerialization.data(withJSONObject: ["cols": 200, "rows": 50, "cwd": NSNull(), "cmd": cmd])
                var f = Data([0x01]); var len = UInt32(open.count).bigEndian
                withUnsafeBytes(of: &len) { f.append(contentsOf: $0) }; f.append(open)
                f.withUnsafeBytes { _ = write(conn.fileDescriptor, $0.baseAddress!, $0.count) }
                let fd = conn.fileDescriptor
                Thread.detachNewThread {
                    var buf = Data(), chunk = [UInt8](repeating: 0, count: 65536), code: Int?
                    loop: while true {
                        let n = read(fd, &chunk, chunk.count)
                        if n <= 0 { break }
                        buf.append(contentsOf: chunk[0..<n])
                        while buf.count >= 5 {
                            let l = Int(buf[buf.startIndex + 1]) << 24 | Int(buf[buf.startIndex + 2]) << 16
                                | Int(buf[buf.startIndex + 3]) << 8 | Int(buf[buf.startIndex + 4])
                            guard buf.count >= 5 + l else { break }
                            let t = buf[buf.startIndex], p = buf.subdata(in: buf.startIndex + 5 ..< buf.startIndex + 5 + l)
                            buf.removeSubrange(buf.startIndex ..< buf.startIndex + 5 + l)
                            if t == 0x02 { output(p) }
                            if t == 0x04 { code = ((try? JSONSerialization.jsonObject(with: p)) as? [String: Any])?["code"] as? Int ?? -1; break loop }
                            if t == 0x05 { output(p); code = -2; break loop }
                        }
                    }
                    DispatchQueue.main.async { withExtendedLifetime(conn) { done(code.map { .success($0) } ?? .failure(NSError(domain: "pty-eof", code: 1))) } }
                }
            }
        }
    }
    attempt()
}

/// Writer: numbered files with random payload; a record lands in the ledger only after file + dir fsync,
/// then the ledger itself is fsync'd. Anything in the ledger must survive a power cut.
let writerScript = #"""
set -eu
D=/home/claude/soak; mkdir -p "$D/data"; cd "$D"
L=ledger.txt; touch "$L"; rm -f finished
n=$(wc -l < "$L"); end=$(( $(date +%s) + WRITE_SECS ))
echo SOAK-WRITER-START n=$n
while [ "$(date +%s)" -lt "$end" ]; do
  n=$((n+1)); f=data/f$n.bin
  head -c $(( (RANDOM % 2048 + 1) * 1024 )) /dev/urandom > "$f.tmp"
  python3 -c 'import os,sys; fd=os.open(sys.argv[1],os.O_RDONLY); os.fsync(fd)' "$f.tmp"
  mv "$f.tmp" "$f"
  python3 -c 'import os; fd=os.open("data",os.O_RDONLY); os.fsync(fd)'
  echo "$(sha256sum "$f")" >> "$L"
  python3 -c 'import os; fd=os.open("ledger.txt",os.O_RDONLY); os.fsync(fd)'
  [ $((n % 25)) -eq 0 ] && echo SOAK-WRITER n=$n
done
# The cut can swallow the last line on its way to the host. This file tells the next boot.
: > finished
python3 -c 'import os; [os.fsync(os.open(p,os.O_RDONLY)) for p in ("finished",".")]'
echo SOAK-WRITER-DONE n=$n
"""#

let verifyScript = #"""
set -u
D=/home/claude/soak; cd "$D" 2>/dev/null || { echo SOAK-VERIFY-NODIR; exit 3; }
# The last ledger line may be torn by the cut (append not atomic): ignore an incomplete final line only.
total=$(wc -l < ledger.txt); bad=0
[ ! -e finished ] || echo "SOAK-WRITER-DONE n=$total (before the power cut)"
head -n "$total" ledger.txt | sha256sum --quiet -c - 2>&1 | head -20; bad=${PIPESTATUS[1]}
# Kernel filesystem / block-layer errors only. journald's "journal corrupted or uncleanly shut down" after a
# power cut is expected userspace noise, and ext4 "recovery complete" is the journal replay working as designed.
errs=$(sudo dmesg --kernel | grep -Ei 'EXT4-fs (error|warning)|EXT4-fs.*(corrupt|inconsistent)|I/O error|Buffer I/O|blk_update_request|critical medium' || true)
[ -n "$errs" ] && echo "$errs"
echo "SOAK-VERIFY files=$total checksum_rc=$bad kernel_errors=$( [ -n "$errs" ] && echo yes || echo no )"
[ "$bad" -eq 0 ] && [ -z "$errs" ] && exit 0 || exit 1
"""#

/// Without a NIC guestd enters maintenance mode and never listens on PTY port 1025.
/// Keep the other end open until this boot stops. Nothing reads or forwards packets.
func configureSoakNetwork(_ config: VZVirtualMachineConfiguration) throws -> FileHandle {
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let nic = VZVirtioNetworkDeviceConfiguration()
    nic.attachment = VZFileHandleNetworkDeviceAttachment(
        fileHandle: FileHandle(fileDescriptor: pair[0], closeOnDealloc: true))
    config.networkDevices = [nic]
    return FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
}

func soak(_ a: Args) {
    let tag = a.map["tag"] ?? "vm"
    let serial = try! SerialTap(url: URL(fileURLWithPath: a.req("serial-log")))
    let writeSecs = a.int("write-secs", 120), killAfter = a.int("kill-after", 45)
    func makeVM() -> (VZVirtualMachine, FileHandle) {
        do {
            let c = try baseConfig(disk: a.req("disk"), efi: a.req("efi"), createEFI: false,
                                   cpus: a.int("cpus", 2), memMiB: a.int("mem-mib", 2048), serial: serial)
            let peer = try configureSoakNetwork(c)
            try c.validate()
            return (VZVirtualMachine(configuration: c), peer)
        } catch { die("config: \(error)") }
    }
    let d = Delegate()
    /// Whole lines only: a marker can be split between two frames.
    func lines(_ onLine: @escaping (String) -> Void = { _ in }) -> (Data) -> Void {
        var pending = Data()
        return { data in
            pending.append(data)
            while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let l = String(decoding: pending[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                pending = Data(pending[pending.index(after: end)...])
                if l.hasPrefix("SOAK") || l.contains("FAILED") || l.contains(": ") { log("[\(tag)] \(l)") }
                onLine(l)
            }
        }
    }

    // Phase 1: boot, start writer, cut power kill-after seconds into the writing.
    let (vm1, writePeer) = makeVM()
    vm1.delegate = d
    d.stopped = { _ in log("[\(tag)] vm stopped unexpectedly in write phase"); exit(1) }
    vm1.start { r in
        if case .failure(let e) = r { die("start: \(e)") }
        log("[\(tag)] boot 1 (write)")
        var cut = false
        func cutPower() {
            cut = true
            log("[\(tag)] FORCED POWER-OFF")
            d.stopped = nil
            vm1.stop { err in
                if let err { die("force stop: \(err)") }
                try? writePeer.close()
                // Phase 2: boot again and verify.
                let (vm2, verifyPeer) = makeVM()
                vm2.delegate = d
                d.stopped = { _ in log("[\(tag)] vm stopped unexpectedly in verify phase"); exit(1) }
                vm2.start { r in
                    if case .failure(let e) = r { die("restart: \(e)") }
                    log("[\(tag)] boot 2 (verify)")
                    runInGuest(vm2, cmd: ["bash", "-c", verifyScript], timeout: 180, output: lines()) { r in
                        let code: Int32 = { if case .success(let c) = r { return Int32(c) }; return 9 }()
                        log("[\(tag)] verify exit=\(code)")
                        // Clean shutdown so the next round starts from a consistent disk.
                        d.stopped = { _ in
                            try? verifyPeer.close()
                            exit(code)
                        }
                        try? vm2.requestStop()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { vm2.stop { _ in exit(code) } }
                    }
                }
            }
        }
        let output = lines { l in
            guard l.hasPrefix("SOAK-WRITER-START") else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(killAfter)) { cutPower() }
        }
        runInGuest(vm1, cmd: ["bash", "-c", "WRITE_SECS=\(writeSecs); " + writerScript], timeout: 180, output: output) { r in
            // The cut itself ends the writer. Before that, there is no write left to interrupt.
            guard !cut else { return }
            log("[\(tag)] writer ended before the power cut: \(r)")
            exit(1)
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(killAfter + writeSecs + 600)) { log("[\(tag)] soak timeout"); exit(1) }
    dispatchMain()
}

let argv = Array(CommandLine.arguments.dropFirst())
switch argv.first {
case "provision": provision(Args(Array(argv.dropFirst())))
case "soak": soak(Args(Array(argv.dropFirst())))
default: die("usage: cchimg provision|soak …")
}
