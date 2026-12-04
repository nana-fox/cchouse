import Darwin
import Foundation
import Virtualization

// cchimg provision --disk D --efi E --seed S.iso --serial-log L [--timeout 2400] [--cpus 4] [--mem-mib 4096]
//   With --offline-repo DIR: boots with a read-only cchdeb share, no NIC and no vsock.
//   Optional --kernel FILE --initrd FILE --root-partuuid UUID gives the builder a pre-cloud-init mask.
//   Otherwise uses builder-only NAT. resolve --manifest-output DIR uses NAT and writes to cchout.
// cchimg soak --disk D --efi E --serial-log L --write-secs N --kill-after M [--tag T]
//   Boots a clone with NO network device, runs a fsync'd write workload through cch-guestd's PTY (vsock 1025),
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
    private var buf = Data()
    private let lock = NSLock()
    private let pipe = Pipe() // retained for the VM's lifetime (a dropped Pipe silently loses the console)
    var onLine: ((String) -> Void)?

    init(url: URL) throws {
        self.url = url
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: 0)
    }

    /// Pipe whose read end is tee'd into the log file and scanned line by line.
    func attachment() -> VZFileHandleSerialPortAttachment {
        let p = pipe
        p.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.fh.write(d)
            var lines: [String] = []
            self.lock.lock()
            self.buf.append(d)
            while let newline = self.buf.firstIndex(of: 0x0A) {
                lines.append(String(decoding: self.buf[..<newline], as: UTF8.self))
                self.buf.removeSubrange(...newline)
            }
            self.lock.unlock()
            for l in lines { self.onLine?(l) }
        }
        return VZFileHandleSerialPortAttachment(fileHandleForReading: nil,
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

func sharedDirectory(tag: String, path: String, readOnly: Bool) -> VZVirtioFileSystemDeviceConfiguration {
    let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
    let directory = VZSharedDirectory(url: URL(fileURLWithPath: path, isDirectory: true), readOnly: readOnly)
    device.share = VZSingleDirectoryShare(directory: directory)
    return device
}

func provision(_ a: Args, resolving: Bool = false) {
    let serial = try! SerialTap(url: URL(fileURLWithPath: a.req("serial-log")))
    let offlineRepo = a.map["offline-repo"]
    let requiresExitMarker = resolving || offlineRepo != nil
    let marker = resolving ? "CCH-MANIFEST-READY" : "CCH-PROVISIONED"
    let cfg: VZVirtualMachineConfiguration
    do {
        cfg = try baseConfig(disk: a.req("disk"), efi: a.req("efi"), createEFI: true,
                             cpus: a.int("cpus", 4), memMiB: a.int("mem-mib", 4096), serial: serial)
        let seed = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: a.req("seed")), readOnly: true)
        cfg.storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: seed))
        if let offlineRepo {
            guard !resolving else { die("resolve requires networking") }
            cfg.socketDevices = []
            cfg.directorySharingDevices = [sharedDirectory(tag: "cchdeb", path: offlineRepo, readOnly: true)]
            if let kernel = a.map["kernel"] {
                guard let partUUID = UUID(uuidString: a.req("root-partuuid")) else { die("invalid root partition UUID") }
                let boot = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: kernel))
                boot.initialRamdiskURL = URL(fileURLWithPath: a.req("initrd"))
                // cloud-init-network orders itself After=wait-online, so bootcmd alone is too late.
                boot.commandLine = "root=PARTUUID=\(partUUID.uuidString.lowercased()) ro console=hvc0 systemd.mask=systemd-networkd-wait-online.service"
                cfg.bootLoader = boot
            }
        } else {
            let nic = VZVirtioNetworkDeviceConfiguration()
            nic.attachment = VZNATNetworkDeviceAttachment()
            nic.macAddress = VZMACAddress.randomLocallyAdministered()
            cfg.networkDevices = [nic]
            if resolving {
                cfg.socketDevices = []
                cfg.directorySharingDevices = [sharedDirectory(tag: "cchout", path: a.req("manifest-output"), readOnly: false)]
            }
        }
        try cfg.validate()
    } catch { die("config: \(error)") }

    let started = ProcessInfo.processInfo.systemUptime
    func elapsed() -> String { String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started) }
    log("config nic=\(cfg.networkDevices.count) vsock=\(cfg.socketDevices.count) shares=\(cfg.directorySharingDevices.count) serial=\(cfg.serialPorts.count)")
    serial.onLine = { l in
        let line = l.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("CCH-") { log("guest +\(elapsed())s: \(line)") }
    }
    let vm = VZVirtualMachine(configuration: cfg)
    let d = Delegate()
    vm.delegate = d
    d.stopped = { err in
        if let err { log("vm error: \(err)"); exit(1) }
        log("guest halted +\(elapsed())s")
        // The console pipe may still hold the last lines when guestDidStop fires: decide from the log file.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            let bytes = (try? Data(contentsOf: serial.url)) ?? Data()
            let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
            let exits = lines.filter { $0.hasPrefix("CCH-SCRIPT-EXIT ") }
            if lines.contains(Substring(marker)),
               !lines.contains(where: { $0.hasPrefix("CCH-PROVISION-FAILED") }),
               !requiresExitMarker || exits == ["CCH-SCRIPT-EXIT 0"] {
                log("provision ok"); exit(0)
            }
            log("provision FAILED (see serial log)"); exit(1)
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

// MARK: verify a disposable clone via its real guestd PTY

let cloneProbe = #"""
set -eu
expected="$1"
pid="$(systemctl show -p MainPID --value cch-guestd.service)"
path="$(sudo readlink "/proc/$pid/exe")"
test "$path" = "$expected"
echo "CCH-CLONE guestd=$path"
if [ "$expected" = /mnt/cchbin/cch-guestd ]; then
    test "$(findmnt -n -o FSTYPE /mnt/cchbin)" = virtiofs
    findmnt -n -o OPTIONS /mnt/cchbin | grep -qw ro
elif mountpoint -q /mnt/cchbin; then
    exit 1
fi

id="$(cat /etc/machine-id)"
[[ "$id" =~ ^[0-9a-f]{32}$ ]]
echo "CCH-CLONE machine-id=$id"
# guestd can accept PTYs before the first-boot key generation has finished.
for _ in $(seq 1 30); do
    if systemctl is-active --quiet ssh.service; then break; fi
    sleep 1
done
systemctl is-active --quiet ssh.service
for type in rsa ecdsa ed25519; do
    fingerprint="$(ssh-keygen -lf "/etc/ssh/ssh_host_${type}_key.pub" | cut -d' ' -f2)"
    [[ "$fingerprint" =~ ^SHA256:[A-Za-z0-9+/]+$ ]]
    echo "CCH-CLONE ssh-$type=$fingerprint"
done

test -z "$(find /etc/apt/sources.list.d -name '*cch*' -print)"
grep -q 'trixie-security' /etc/apt/sources.list.d/debian.sources
echo "CCH-CLONE apt-sources=$(sha256sum /etc/apt/sources.list.d/debian.sources | cut -d' ' -f1)"

export DISPLAY=:0 XAUTHORITY="$HOME/.Xauthority"
for _ in $(seq 1 60); do
    if pgrep -u claude -x chromium >/dev/null &&
       wm="$(xprop -root _NET_SUPPORTING_WM_CHECK | awk '/window id/ {print $NF}')" &&
       [ -n "$wm" ] && xprop -id "$wm" _NET_WM_NAME | grep -iq openbox; then
        chromium --version
        echo 'CCH-CLONE X11=ok Openbox=ok Chromium=ok'
        exit 0
    fi
    sleep 1
done
exit 1
"""#

func verifyClone(_ a: Args) {
    let serial = try! SerialTap(url: URL(fileURLWithPath: a.req("serial-log")))
    let shared = a.map["guest-bin"]
    let cfg: VZVirtualMachineConfiguration
    do {
        cfg = try baseConfig(disk: a.req("disk"), efi: a.req("efi"), createEFI: false,
                             cpus: a.int("cpus", 4), memMiB: a.int("mem-mib", 4096), serial: serial)
        if let shared {
            cfg.directorySharingDevices = [sharedDirectory(tag: "cchbin", path: shared, readOnly: true)]
        }
        let gpu = VZVirtioGraphicsDeviceConfiguration()
        gpu.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1280, heightInPixels: 800)]
        cfg.graphicsDevices = [gpu]
        cfg.keyboards = [VZUSBKeyboardConfiguration()]
        cfg.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        try cfg.validate()
    } catch { die("config: \(error)") }

    let vm = VZVirtualMachine(configuration: cfg)
    let delegate = Delegate()
    vm.delegate = delegate
    delegate.stopped = { _ in die("clone halted before the probe finished") }
    let expected = shared == nil ? "/usr/local/bin/cch-guestd" : "/mnt/cchbin/cch-guestd"
    vm.start { result in
        if case .failure(let error) = result { die("start: \(error)") }
        runInGuest(vm, cmd: ["bash", "-ec", cloneProbe, "clone-probe", expected], timeout: 120,
                   output: { FileHandle.standardOutput.write($0) }) { result in
            let code: Int32
            switch result {
            case .success(let status): code = status == 0 ? 0 : 1
            case .failure(let error): log("clone probe: \(error)"); code = 1
            }
            log("clone probe exit=\(code)")
            delegate.stopped = { error in
                if let error { die("clone shutdown: \(error)") }
                log("clone halted")
                exit(code)
            }
            do { try vm.requestStop() } catch { die("clone shutdown request: \(error)") }
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(240)) { die("clone probe timeout") }
    dispatchMain()
}

/// Writer: numbered files with random payload; a record lands in the ledger only after file + dir fsync,
/// then the ledger itself is fsync'd. Anything in the ledger must survive a power cut.
let writerScript = #"""
set -eu
D=/home/claude/soak; mkdir -p "$D/data"; cd "$D"
L=ledger.txt; touch "$L"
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
echo SOAK-WRITER-DONE n=$n
"""#

let verifyScript = #"""
set -u
D=/home/claude/soak; cd "$D" 2>/dev/null || { echo SOAK-VERIFY-NODIR; exit 3; }
# The last ledger line may be torn by the cut (append not atomic): ignore an incomplete final line only.
total=$(wc -l < ledger.txt); bad=0
head -n "$total" ledger.txt | sha256sum --quiet -c - 2>&1 | head -20; bad=${PIPESTATUS[1]}
# Kernel filesystem / block-layer errors only. journald's "journal corrupted or uncleanly shut down" after a
# power cut is expected userspace noise, and ext4 "recovery complete" is the journal replay working as designed.
errs=$(sudo dmesg --kernel | grep -Ei 'EXT4-fs (error|warning)|EXT4-fs.*(corrupt|inconsistent)|I/O error|Buffer I/O|blk_update_request|critical medium' || true)
[ -n "$errs" ] && echo "$errs"
echo "SOAK-VERIFY files=$total checksum_rc=$bad kernel_errors=$( [ -n "$errs" ] && echo yes || echo no )"
[ "$bad" -eq 0 ] && [ -z "$errs" ] && exit 0 || exit 1
"""#

func soak(_ a: Args) {
    let tag = a.map["tag"] ?? "vm"
    let serial = try! SerialTap(url: URL(fileURLWithPath: a.req("serial-log")))
    let writeSecs = a.int("write-secs", 120), killAfter = a.int("kill-after", 45)
    func makeVM() -> VZVirtualMachine {
        do {
            let c = try baseConfig(disk: a.req("disk"), efi: a.req("efi"), createEFI: false,
                                   cpus: a.int("cpus", 2), memMiB: a.int("mem-mib", 2048), serial: serial)
            try c.validate()
            return VZVirtualMachine(configuration: c)
        } catch { die("config: \(error)") }
    }
    let d = Delegate()
    let out: (Data) -> Void = { data in
        for l in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where l.hasPrefix("SOAK") || l.contains("FAILED") || l.contains(": ") {
            log("[\(tag)] \(l)")
        }
    }

    // Phase 1: boot, start writer, cut power after kill-after seconds.
    let vm1 = makeVM(); vm1.delegate = d
    d.stopped = { _ in log("[\(tag)] vm stopped unexpectedly in write phase"); exit(1) }
    vm1.start { r in
        if case .failure(let e) = r { die("start: \(e)") }
        log("[\(tag)] boot 1 (write)")
        runInGuest(vm1, cmd: ["bash", "-c", "WRITE_SECS=\(writeSecs); " + writerScript], timeout: 180, output: out) { r in
            if case .failure(let e) = r { log("[\(tag)] writer: \(e)") }
        }
        // Count from when the guest daemon answers, approximated by boot + 20 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(killAfter + 20)) {
            log("[\(tag)] FORCED POWER-OFF")
            d.stopped = nil
            vm1.stop { err in
                if let err { die("force stop: \(err)") }
                // Phase 2: boot again and verify.
                let vm2 = makeVM(); vm2.delegate = d
                d.stopped = { _ in log("[\(tag)] vm stopped unexpectedly in verify phase"); exit(1) }
                vm2.start { r in
                    if case .failure(let e) = r { die("restart: \(e)") }
                    log("[\(tag)] boot 2 (verify)")
                    runInGuest(vm2, cmd: ["bash", "-c", verifyScript], timeout: 180, output: out) { r in
                        let code: Int32 = { if case .success(let c) = r { return Int32(c) }; return 9 }()
                        log("[\(tag)] verify exit=\(code)")
                        // Clean shutdown so the next round starts from a consistent disk.
                        d.stopped = { _ in exit(code) }
                        try? vm2.requestStop()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { vm2.stop { _ in exit(code) } }
                    }
                }
            }
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(killAfter + writeSecs + 600)) { log("[\(tag)] soak timeout"); exit(1) }
    dispatchMain()
}

let argv = Array(CommandLine.arguments.dropFirst())
switch argv.first {
case "provision": provision(Args(Array(argv.dropFirst())))
case "resolve": provision(Args(Array(argv.dropFirst())), resolving: true)
case "verify-clone": verifyClone(Args(Array(argv.dropFirst())))
case "soak": soak(Args(Array(argv.dropFirst())))
default: die("usage: cchimg provision|resolve|verify-clone|soak …")
}
