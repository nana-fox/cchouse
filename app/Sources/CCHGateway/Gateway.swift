import CCHGatewayC
import Darwin
import Foundation
import os

/// Swift owner of one `CchGateway` handle (docs/contracts/gateway-ffi.md).
///
/// - `guestFD` is the `out[1]` end for `VZFileHandleNetworkDeviceAttachment`; it stays open until `stop()`.
/// - Calls are serialized on a private queue. The C callback only hops the state to `onState`'s queue.
/// - Every callback carries the *arming epoch* that was current when Rust emitted it. `pause()` and
///   `setProxy()` each start a new epoch before calling into Rust, and `setProxy()` pauses first, so a
///   `.pausedDisconnected` tagged with the epoch `setProxy()` returned can only mean that this upstream
///   failed its probe (first or later) or the link died — never our own pause/revoke.
public final class Gateway: @unchecked Sendable {
    public enum State: Int32, Sendable {
        case pausedDisconnected = 0, connected = 1
    }

    public enum PauseReason: Int32, Equatable, Sendable {
        case none = 0
        case probeFailed = 1
        case dnsHijack = 2
        case proxyAuth = 3
    }

    public struct ConfirmSample: Equatable, Sendable {
        public enum Trigger: UInt8, Equatable, Sendable {
            case stall = 0
            case fastFail = 1
        }

        public enum Winner: UInt8, Equatable, Sendable {
            case warm = 0
            case cold = 1
            case business = 2
        }

        public let seq: UInt64
        public let monotonicMs: UInt64
        public let trigger: Trigger
        public let hadWarm: Bool
        public let startedCold: Bool
        public let winner: Winner
        public let queueWaitMs: UInt32
        public let firstProofMs: UInt32

        public init(seq: UInt64, monotonicMs: UInt64, trigger: Trigger,
                    hadWarm: Bool, startedCold: Bool, winner: Winner,
                    queueWaitMs: UInt32, firstProofMs: UInt32) {
            self.seq = seq
            self.monotonicMs = monotonicMs
            self.trigger = trigger
            self.hadWarm = hadWarm
            self.startedCold = startedCold
            self.winner = winner
            self.queueWaitMs = queueWaitMs
            self.firstProofMs = firstProofMs
        }
    }

    public struct HealthStats: Equatable, Sendable {
        public let generation: UInt64
        public let nowMonotonicMs: UInt64
        public let lastAdmitMs: UInt32
        public let totalRounds: UInt64
        public let samples: [ConfirmSample]

        public init(generation: UInt64, nowMonotonicMs: UInt64, lastAdmitMs: UInt32,
                    totalRounds: UInt64, samples: [ConfirmSample]) {
            self.generation = generation
            self.nowMonotonicMs = nowMonotonicMs
            self.lastAdmitMs = lastAdmitMs
            self.totalRounds = totalRounds
            self.samples = samples
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case invalid, io, flushFailed, stopped, code(Int32)
        init(_ rc: Int32) {
            switch rc {
            case Int32(CCH_GATEWAY_INVALID): self = .invalid
            case Int32(CCH_GATEWAY_IO): self = .io
            case Int32(CCH_GATEWAY_FLUSH_FAILED): self = .flushFailed
            default: self = .code(rc)
            }
        }
        public var description: String {
            switch self {
            case .invalid: return "gateway: invalid argument"
            case .io: return "gateway: I/O error"
            case .flushFailed: return "gateway: guest reset flush failed (paused until recreated)"
            case .stopped: return "gateway: stopped"
            case .code(let c): return "gateway: error \(c)"
            }
        }
    }

    private final class FlushLatch: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        var failed: Bool { state.withLock { $0 } }
        func markFailed() { state.withLock { $0 = true } }
    }

    /// Boxed callback context; kept alive until `cch_gateway_stop` returns.
    private final class Context {
        let queue: DispatchQueue
        let handler: (State, UInt64, PauseReason) -> Void
        let onFlushFailure: (() -> Void)?
        let flushLatch: FlushLatch
        private let lock = NSLock()
        private var _epoch: UInt64 = 0
        private weak var _gateway: Gateway?
        init(queue: DispatchQueue, handler: @escaping (State, UInt64, PauseReason) -> Void, onFlushFailure: (() -> Void)?,
             flushLatch: FlushLatch) {
            self.queue = queue
            self.handler = handler
            self.onFlushFailure = onFlushFailure
            self.flushLatch = flushLatch
        }
        var epoch: UInt64 { lock.withLock { _epoch } }
        var currentGateway: Gateway? { lock.withLock { _gateway } }
        func attach(_ gateway: Gateway) { lock.withLock { _gateway = gateway } }
        func advance() -> UInt64 { lock.withLock { _epoch &+= 1; return _epoch } }
    }

    public let guestFD: Int32
    private var handle: OpaquePointer?
    private static let serialQueueKey = DispatchSpecificKey<UUID>()
    private let serialQueueToken = UUID()
    private let serial: DispatchQueue
    private let flushLatch = FlushLatch()
    private let context: Unmanaged<Context>
    #if DEBUG
    internal var onStopOnSerialForTesting: (@Sendable () -> Void)?
    internal var onBeforeHealthStatsReadForTesting: (@Sendable () -> Void)?
    #endif

    /// Non-blocking snapshot of whether this gateway handle has permanently failed a guest reset flush.
    public var hasFlushFailed: Bool { flushLatch.failed }

    /// Creates the socketpair and starts the gateway (PAUSED_DISCONNECTED).
    public convenience init(callbackQueue: DispatchQueue = .main, onState: @escaping (State) -> Void) throws {
        try self.init(callbackQueue: callbackQueue, onStateEpoch: { s, _ in onState(s) })
    }

    /// A flush failure is permanent for this handle, regardless of arming epoch. Callers without
    /// a terminal failure handler still observe the gateway as paused.
    public convenience init(callbackQueue: DispatchQueue = .main, onFlushFailure: (() -> Void)? = nil,
                            onStateEpoch: @escaping (State, UInt64) -> Void) throws {
        try self.init(callbackQueue: callbackQueue, onFlushFailure: onFlushFailure,
                      onStateChange: { state, epoch, _ in onStateEpoch(state, epoch) })
    }

    /// A flush failure is permanent for this handle, regardless of arming epoch. Callers receive
    /// the gateway's pause reason when `.pausedDisconnected` is reported for the active epoch.
    public init(callbackQueue: DispatchQueue = .main, onFlushFailure: (() -> Void)? = nil,
                onStateChange: @escaping (State, UInt64, PauseReason) -> Void) throws {
        var fds: [Int32] = [-1, -1]
        let rc = fds.withUnsafeMutableBufferPointer { cch_gateway_socketpair($0.baseAddress) }
        guard rc == Int32(CCH_GATEWAY_OK) else { throw Failure(rc) }
        let latch = self.flushLatch
        let ctx = Unmanaged.passRetained(Context(queue: callbackQueue, handler: onStateChange,
                                                 onFlushFailure: onFlushFailure, flushLatch: latch))
        var out: OpaquePointer?
        let callback: CchGatewayStateCallback = { state, raw in
            guard let raw else { return }
            let ctx = Unmanaged<Context>.fromOpaque(raw).takeUnretainedValue()
            if state == Int32(CCH_GATEWAY_FLUSH_FAILED) {
                ctx.flushLatch.markFailed()
                if let failed = ctx.onFlushFailure {
                    ctx.queue.async { failed() }
                    return
                }
            }
            let s = State(rawValue: state) ?? .pausedDisconnected
            let epoch = ctx.epoch // read on the Rust thread, at emission time
            ctx.queue.async {
                let reason: PauseReason
                if s == .pausedDisconnected, let gw = ctx.currentGateway, ctx.epoch == epoch {
                    reason = gw.lastPauseReason
                } else {
                    reason = .none
                }
                ctx.handler(s, epoch, reason)
            }
        }
        let started = cch_gateway_start(fds[0], callback, ctx.toOpaque(), &out)
        close(fds[0]) // start dup()s it (or failed); our copy is no longer needed
        guard started == Int32(CCH_GATEWAY_OK), let out else {
            close(fds[1]); ctx.release()
            throw Failure(started)
        }
        let queue = DispatchQueue(label: "cchouse.gateway")
        queue.setSpecific(key: Self.serialQueueKey, value: serialQueueToken)
        serial = queue
        handle = out
        guestFD = fds[1]
        context = ctx
        ctx.takeUnretainedValue().attach(self)
    }

    deinit { stop() }

    /// Points the gateway at a numeric IPv4 SOCKS5 endpoint (local Xray or a direct SOCKS5 node).
    /// Old flows are revoked before return; wait for `.connected`. Returns this arming's epoch: the
    /// gateway's first probe result (and any later loss) arrives tagged with it.
    @discardableResult
    public func setProxy(ipv4: String, port: UInt16, user: String?, pass: String?) throws -> UInt64 {
        guard (user == nil) == (pass == nil),
              !ipv4.utf8.contains(0),
              !(user?.utf8.contains(0) ?? false),
              !(pass?.utf8.contains(0) ?? false) else {
            throw Failure.invalid
        }
        return try serial.sync {
            guard let h = handle else { throw Failure.stopped }
            guard !flushLatch.failed else { throw Failure.flushFailed }
            // Revoke under a throw-away epoch so the resulting PAUSED callback is never mistaken for
            // this arming's probe failure; set_proxy then starts from paused and emits nothing itself.
            _ = context.takeUnretainedValue().advance()
            let paused = cch_gateway_pause(h)
            if paused == Int32(CCH_GATEWAY_FLUSH_FAILED) { flushLatch.markFailed() }
            guard paused == Int32(CCH_GATEWAY_OK) else { throw Failure(paused) }
            let epoch = context.takeUnretainedValue().advance()
            let rc: Int32
            if let user, let pass {
                rc = cch_gateway_set_proxy(h, ipv4, port, user, pass)
            } else {
                rc = cch_gateway_set_proxy(h, ipv4, port, nil, nil)
            }
            if rc == Int32(CCH_GATEWAY_FLUSH_FAILED) { flushLatch.markFailed() }
            guard rc == Int32(CCH_GATEWAY_OK) else { throw Failure(rc) }
            return epoch
        }
    }

    /// Cancels upstream connections (≤1 s). Always leaves the gateway paused.
    @discardableResult
    public func pause() -> Failure? {
        serial.sync {
            guard let h = handle else { return nil }
            _ = context.takeUnretainedValue().advance()
            let rc = cch_gateway_pause(h)
            if rc == Int32(CCH_GATEWAY_FLUSH_FAILED) { flushLatch.markFailed() }
            return rc == Int32(CCH_GATEWAY_OK) ? nil : Failure(rc)
        }
    }

    /// Revokes, joins and frees the handle; closes the guest fd. Idempotent.
    /// Safe when invoked from `deinit` while executing on `serial` (avoids same-queue `serial.sync` deadlock).
    public func stop() {
        if DispatchQueue.getSpecific(key: Self.serialQueueKey) == serialQueueToken {
            stopOnSerial()
        } else {
            serial.sync { stopOnSerial() }
        }
    }

    private func stopOnSerial() {
        guard let h = handle else { return }
        handle = nil
        _ = cch_gateway_stop(h)
        context.release()
        close(guestFD)
        #if DEBUG
        onStopOnSerialForTesting?()
        #endif
    }

    /// Asynchronously reads a raw per-generation health confirmation snapshot on `serial`
    /// and delivers a pure Swift value copy on `queue`. Never touches the C handle outside
    /// `serial` and never reads after `stop()`.
    public func healthStats(
        deliverOn queue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<HealthStats, Failure>) -> Void
    ) {
        serial.async { [weak self] in
            guard let self else {
                queue.async { completion(.failure(.stopped)) }
                return
            }
            #if DEBUG
            self.onBeforeHealthStatsReadForTesting?()
            #endif
            let result = self.readHealthStatsOnSerial()
            queue.async { completion(result) }
        }
    }

    private func readHealthStatsOnSerial() -> Result<HealthStats, Failure> {
        guard let h = handle else { return .failure(.stopped) }
        var raw = CchGatewayHealthStats()
        raw.struct_size = UInt32(MemoryLayout<CchGatewayHealthStats>.size)
        let rc = cch_gateway_health_stats(h, &raw)
        guard rc == Int32(CCH_GATEWAY_OK) else {
            return .failure(Failure(rc))
        }
        let count = min(Int(raw.sample_count), Int(CCH_GATEWAY_HEALTH_STATS_CAPACITY))
        var samples: [ConfirmSample] = []
        samples.reserveCapacity(count)
        withUnsafeBytes(of: raw.samples) { rawBytes in
            let buf = rawBytes.bindMemory(to: CchGatewayConfirmSample.self)
            for i in 0..<count {
                let s = buf[i]
                let trigger = ConfirmSample.Trigger(rawValue: s.trigger) ?? .stall
                let winner = ConfirmSample.Winner(rawValue: s.winner) ?? .business
                samples.append(ConfirmSample(
                    seq: s.seq,
                    monotonicMs: s.monotonic_ms,
                    trigger: trigger,
                    hadWarm: s.had_warm != 0,
                    startedCold: s.started_cold != 0,
                    winner: winner,
                    queueWaitMs: s.queue_wait_ms,
                    firstProofMs: s.first_proof_ms
                ))
            }
        }
        return .success(HealthStats(
            generation: raw.generation,
            nowMonotonicMs: raw.now_monotonic_ms,
            lastAdmitMs: raw.last_admit_ms,
            totalRounds: raw.total_rounds,
            samples: samples
        ))
    }

    /// Read-only query of the most recent automatic pause reason (serialized with handle calls).
    public var lastPauseReason: PauseReason {
        serial.sync {
            guard let h = handle else { return .none }
            return PauseReason(rawValue: cch_gateway_last_pause_reason(h)) ?? .none
        }
    }

    public var isRunning: Bool { serial.sync { handle != nil } }
}

/// Reserved IPv4 space the gateway refuses to CONNECT to — read from the gateway itself
/// (`cch_gateway_reserved_ipv4_ranges`, rust/cch-gateway/src/policy.rs). The Swift side keeps no copy.
public enum ReservedIPv4 {
    public struct Range: Equatable, Sendable, CustomStringConvertible {
        public var network: UInt32
        public var prefix: UInt8
        public var mask: UInt32 { prefix == 0 ? 0 : UInt32.max << (32 - UInt32(prefix)) }
        public var description: String {
            "\(network >> 24).\(network >> 16 & 0xff).\(network >> 8 & 0xff).\(network & 0xff)/\(prefix)"
        }
    }

    /// Process-lifetime table owned by the Rust library (no free needed).
    public static let ranges: [Range] = {
        let n = cch_gateway_reserved_ipv4_count()
        guard n > 0, let p = cch_gateway_reserved_ipv4_ranges() else { return [] }
        return UnsafeBufferPointer(start: p, count: n).map { Range(network: $0.network, prefix: $0.prefix) }
    }()

    /// Dotted-quad parse (strict: 4 decimal octets, no leading zeros). Non-IPv4 text is nil.
    public static func parse(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard !p.isEmpty, p.count <= 3, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(p.count > 1 && p.first == "0"), let o = UInt32(p), o <= 255 else { return nil }
            v = v << 8 | o
        }
        return v
    }

    /// True for any address the gateway would refuse; unparsable text counts as reserved (fail closed).
    public static func isReserved(_ s: String) -> Bool {
        guard let ip = parse(s) else { return true }
        return ranges.contains { ip & $0.mask == $0.network & $0.mask }
    }
}
