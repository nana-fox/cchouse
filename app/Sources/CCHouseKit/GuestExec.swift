import CCHCore
import Darwin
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

    private var conn: VZVirtioSocketConnection?
    private var handle: FileHandle?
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
        self.done = done
        Self.live[ObjectIdentifier(self)] = self
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.end(.failure(ExecError("账号环境命令超时")))
        }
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

    func cancel() {
        end(.failure(CancellationError()))
    }

    private func attach(_ c: VZVirtioSocketConnection, cmd: [String]) {
        conn = c
        let h = FileHandle(fileDescriptor: c.fileDescriptor, closeOnDealloc: false)
        handle = h
        h.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil }
            DispatchQueue.main.async { self?.received(data) }
        }
        let frame = PTYFrame.open(cols: 200, rows: 50, cwd: nil, cmd: cmd).encoded()
        let fd = c.fileDescriptor // `c` stays open (self.conn) until end()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = frame.withUnsafeBytes { raw -> Bool in
                var off = 0
                while off < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                    if n <= 0 {
                        if n < 0 && errno == EINTR { continue }
                        return false
                    }
                    off += n
                }
                return true
            }
            if !ok {
                DispatchQueue.main.async { self?.end(.failure(ExecError("无法向账号环境发送命令"))) }
            }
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
        handle?.readabilityHandler = nil
        conn?.close()
        conn = nil
        Self.live[ObjectIdentifier(self)] = nil
        d(r)
    }
}
