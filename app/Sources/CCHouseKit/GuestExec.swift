import CCHCore
import Foundation
import Virtualization

/// One-shot guest command over the PTY channel (vsock 1025): OPEN with `cmd`, drain DATA, report EXIT's code.
@MainActor
final class GuestExec {
    struct ExecError: Error, LocalizedError, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
        var errorDescription: String? { description }
    }

    /// Closes the adopted connection; only called by `end()`.
    private var release: (() -> Void)?
    private var handle: FileHandle?
    /// Own writer per exec: cancelled and drained before `release`, so the OPEN frame can never
    /// land on a reused fd number (#121).
    private var writer: SerialFDWriter?
    private var decoder = PTYFrameDecoder()
    private var done: ((Result<Int, Error>) -> Void)?
    /// Keeps each running exec alive until it reports.
    private static var live: [ObjectIdentifier: GuestExec] = [:]

    static func run(_ vm: VZVirtualMachine, cmd: [String], timeout: TimeInterval) async throws -> Int {
        let exec = GuestExec()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                exec.start(vm, cmd: cmd, timeout: timeout) { result in
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            Task { @MainActor in
                exec.cancel()
            }
        }
    }

    @discardableResult
    static func run(_ vm: VZVirtualMachine, cmd: [String], timeout: TimeInterval,
                    _ done: @escaping (Result<Int, Error>) -> Void) -> GuestExec {
        let exec = GuestExec()
        exec.start(vm, cmd: cmd, timeout: timeout, done)
        return exec
    }

    private func start(_ vm: VZVirtualMachine, cmd: [String], timeout: TimeInterval,
                       _ done: @escaping (Result<Int, Error>) -> Void) {
        begin(timeout: timeout, done)
        Vsock.connectRetrying(vm, port: VsockPort.pty, attempts: 240) { [weak self] r in
            guard let self, self.done != nil else {
                if case .success(let c) = r { c.close() }
                return
            }
            switch r {
            case .failure(let err): self.end(.failure(err))
            case .success(let c): self.attach(c, cmd: cmd)
            }
        }
    }

    /// Arms the timeout and keeps `self` alive until it reports. Internal for tests.
    func begin(timeout: TimeInterval, _ done: @escaping (Result<Int, Error>) -> Void) {
        self.done = done
        Self.live[ObjectIdentifier(self)] = self
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.end(.failure(ExecError("账号环境命令超时")))
        }
    }

    func cancel() {
        end(.failure(CancellationError()))
    }

    private func attach(_ c: VZVirtioSocketConnection, cmd: [String]) {
        attach(fd: c.fileDescriptor, cmd: cmd) { c.close() }
    }

    /// Adopts a connected PTY fd; `release` closes it. Internal so tests can play the guest.
    func attach(fd: Int32, cmd: [String], release: @escaping () -> Void) {
        self.release = release
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        handle = h
        h.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async { self?.received(data) }
        }
        let frame = PTYFrame.open(cols: 200, rows: 50, cwd: nil, cmd: cmd).encoded()
        let w = SerialFDWriter(fd: fd, generation: 1, label: "cchouse.exec.write")
        writer = w
        w.write(frame) { [weak self] in
            DispatchQueue.main.async { self?.end(.failure(ExecError("无法向账号环境发送命令"))) }
        }
    }

    private func received(_ data: Data) {
        guard done != nil else { return }
        if data.isEmpty { return end(.failure(ExecError("账号环境命令连接中断"))) }
        do {
            for f in try decoder.feed(data) {
                switch f.kind {
                case .exit: return end(.success(f.exitCode ?? -1))
                case .error: return end(.failure(ExecError(f.errorMessage ?? "账号环境命令失败")))
                default: continue // command output is never logged or kept
                }
            }
        } catch {
            end(.failure(error))
        }
    }

    private func end(_ r: Result<Int, Error>) {
        guard let d = done else { return }
        done = nil
        // Stop reading → cancel and drain the write → release the fd (same order as GuestChannel).
        handle?.readabilityHandler = nil
        handle = nil
        writer?.cancelAndDrain()
        writer = nil
        release?()
        release = nil
        Self.live[ObjectIdentifier(self)] = nil
        d(r)
    }
}
