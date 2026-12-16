import CCHGatewayC
import os
import XCTest
@testable import CCHGateway

/// Links the real libcch_gateway.a and exercises the frozen ABI without any network access.
final class GatewayTests: XCTestCase {
    func testStartsPausedAndStops() throws {
        let q = DispatchQueue(label: "t")
        let got = expectation(description: "initial paused state")
        got.assertForOverFulfill = false
        var states: [Gateway.State] = []
        let gw = try Gateway(callbackQueue: q) { s in states.append(s); if s == .pausedDisconnected { got.fulfill() } }
        XCTAssertGreaterThanOrEqual(gw.guestFD, 0)
        wait(for: [got], timeout: 5)
        XCTAssertThrowsError(try gw.setProxy(ipv4: "bad-address.invalid", port: 1, user: nil, pass: nil)) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertNil(gw.pause())
        gw.stop()
        XCTAssertFalse(gw.isRunning)
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1, user: nil, pass: nil))
        gw.stop() // idempotent
        q.sync {}
        XCTAssertFalse(states.contains(.connected))
    }

    func testGuestFDIsDatagram() throws {
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "t2")) { _ in }
        defer { gw.stop() }
        var type: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(gw.guestFD, SOL_SOCKET, SO_TYPE, &type, &len), 0)
        XCTAssertEqual(type, SOCK_DGRAM)
    }

    func testSetProxyRejectsMismatchedCredentialsAndEmbeddedNulWithoutCrashing() throws {
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "t3")) { _ in }
        defer { gw.stop() }

        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: "alice", pass: nil)) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: nil, pass: "secret")) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1\0bad", port: 1080, user: nil, pass: nil)) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: "alice\0x", pass: "secret")) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
        XCTAssertThrowsError(try gw.setProxy(ipv4: "127.0.0.1", port: 1080, user: "alice", pass: "sec\0ret")) {
            XCTAssertEqual($0 as? Gateway.Failure, .invalid)
        }
    }

    func testHealthStatsABILayoutAndShortBufferRejection() throws {
        XCTAssertEqual(Int(CCH_GATEWAY_HEALTH_STATS_CAPACITY), 128)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.size, 32)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.alignment, 8)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.seq), 0)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.monotonic_ms), 8)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.trigger), 16)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.had_warm), 17)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.started_cold), 18)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.winner), 19)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.queue_wait_ms), 20)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \.first_proof_ms), 24)
        XCTAssertEqual(MemoryLayout<CchGatewayConfirmSample>.offset(of: \._reserved), 28)

        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.size, 4136)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.alignment, 8)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.struct_size), 0)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \._reserved0), 4)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.generation), 8)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.now_monotonic_ms), 16)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.last_admit_ms), 24)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.sample_count), 28)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.total_rounds), 32)
        XCTAssertEqual(MemoryLayout<CchGatewayHealthStats>.offset(of: \.samples), 40)

        // Direct C ABI short-buffer and reserved-zero verification against real libcch_gateway.a.
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(fds.withUnsafeMutableBufferPointer { cch_gateway_socketpair($0.baseAddress) }, Int32(CCH_GATEWAY_OK))
        var handle: OpaquePointer?
        XCTAssertEqual(cch_gateway_start(fds[0], nil, nil, &handle), Int32(CCH_GATEWAY_OK))
        close(fds[0])
        defer {
            if let handle { _ = cch_gateway_stop(handle) }
            close(fds[1])
        }
        let h = try XCTUnwrap(handle)

        for shortSize in [UInt32(0), UInt32(4), UInt32(16), UInt32(MemoryLayout<CchGatewayHealthStats>.size - 1)] {
            var small: [UInt32] = [shortSize, 0xAAAA_AAAA, 0xBBBB_BBBB, 0xCCCC_CCCC]
            let rc = small.withUnsafeMutableBytes { buf -> Int32 in
                let ptr = buf.baseAddress!.assumingMemoryBound(to: CchGatewayHealthStats.self)
                return cch_gateway_health_stats(h, ptr)
            }
            XCTAssertEqual(rc, Int32(CCH_GATEWAY_INVALID))
            XCTAssertEqual(small, [shortSize, 0xAAAA_AAAA, 0xBBBB_BBBB, 0xCCCC_CCCC])
        }

        var raw = CchGatewayHealthStats()
        raw.struct_size = UInt32(MemoryLayout<CchGatewayHealthStats>.size)
        raw._reserved0 = 0xDEAD_BEEF
        XCTAssertEqual(cch_gateway_health_stats(h, &raw), Int32(CCH_GATEWAY_OK))
        XCTAssertEqual(raw.struct_size, UInt32(MemoryLayout<CchGatewayHealthStats>.size))
        XCTAssertEqual(raw._reserved0, 0)
        XCTAssertEqual(raw.generation, 0)
        XCTAssertEqual(raw.last_admit_ms, 0)
        XCTAssertEqual(raw.sample_count, 0)
        XCTAssertEqual(raw.total_rounds, 0)
        withUnsafeBytes(of: raw.samples) { bytes in
            let buf = bytes.bindMemory(to: CchGatewayConfirmSample.self)
            for i in 0..<Int(CCH_GATEWAY_HEALTH_STATS_CAPACITY) {
                XCTAssertEqual(buf[i]._reserved, 0)
                XCTAssertEqual(buf[i].seq, 0)
            }
        }
    }

    func testHealthStatsSerialReadAndStoppedRejection() throws {
        let gw = try Gateway(callbackQueue: DispatchQueue(label: "t-stats-cb")) { _ in }
        let readExp = expectation(description: "initial health stats")
        let resultBox = OSAllocatedUnfairLock<Result<Gateway.HealthStats, Gateway.Failure>?>(initialState: nil)
        gw.healthStats(deliverOn: DispatchQueue(label: "t-stats-deliver")) { result in
            resultBox.withLock { $0 = result }
            readExp.fulfill()
        }
        wait(for: [readExp], timeout: 5)
        let stats = try XCTUnwrap(resultBox.withLock { $0 }).get()
        XCTAssertEqual(stats.generation, 0)
        XCTAssertEqual(stats.lastAdmitMs, 0)
        XCTAssertEqual(stats.totalRounds, 0)
        XCTAssertTrue(stats.samples.isEmpty)

        gw.stop()
        let stoppedExp = expectation(description: "stopped health stats")
        gw.healthStats(deliverOn: DispatchQueue(label: "t-stats-deliver2")) { result in
            resultBox.withLock { $0 = result }
            stoppedExp.fulfill()
        }
        wait(for: [stoppedExp], timeout: 5)
        XCTAssertEqual(resultBox.withLock { $0 }, .failure(.stopped))
    }

    /// Releasing the final strong reference to `Gateway` while `healthStats()` is executing on `serial`
    /// (without calling `stop()` first) triggers `deinit -> stop()` ON `serial`. Must stop exactly once
    /// with zero deadlock and zero crash.
    func testReleasingLastGatewayReferenceMidHealthStatsOnSerialNeverDeadlocks() throws {
        // 1. Deterministic barrier proof: force `deinit` to run inside the `serial.async` closure.
        for iteration in 0..<12 {
            let stopCount = OSAllocatedUnfairLock(initialState: 0)
            let enteredSerial = DispatchSemaphore(value: 0)
            let allowFinish = DispatchSemaphore(value: 0)
            let stopFinished = expectation(description: "deterministic stop #\(iteration)")
            let callbackDone = expectation(description: "healthStats callback #\(iteration)")

            var gw: Gateway? = try Gateway(callbackQueue: DispatchQueue(label: "t-deinit-cb-\(iteration)")) { _ in }
            gw?.onStopOnSerialForTesting = {
                stopCount.withLock { $0 += 1 }
                stopFinished.fulfill()
            }
            gw?.onBeforeHealthStatsReadForTesting = {
                enteredSerial.signal()
                allowFinish.wait()
            }

            gw?.healthStats(deliverOn: DispatchQueue.global()) { _ in
                callbackDone.fulfill()
            }
            // Wait until the `serial.async` closure has upgraded `self` and is running on `serial`.
            XCTAssertEqual(enteredSerial.wait(timeout: .now() + 5), .success)
            // Drop the ONLY external strong reference WITHOUT calling `stop()`.
            gw = nil
            // Let `serial.async` finish; releasing `self` at closure exit invokes `deinit -> stop()` ON `serial`.
            allowFinish.signal()

            wait(for: [stopFinished, callbackDone], timeout: 5)
            XCTAssertEqual(stopCount.withLock { $0 }, 1, "Gateway must stop exactly once (iter \(iteration))")
        }

        // 2. Concurrent race stress: many concurrent `healthStats()` calls while dropping last strong ref.
        for iteration in 0..<25 {
            let stopCount = OSAllocatedUnfairLock(initialState: 0)
            let stopDone = expectation(description: "stress stop #\(iteration)")
            var gw: Gateway? = try Gateway(callbackQueue: DispatchQueue(label: "t-stress-cb-\(iteration)")) { _ in }
            gw?.onStopOnSerialForTesting = {
                stopCount.withLock { $0 += 1 }
                stopDone.fulfill()
            }
            let group = DispatchGroup()
            for _ in 0..<6 {
                group.enter()
                gw?.healthStats(deliverOn: DispatchQueue.global()) { _ in
                    group.leave()
                }
            }
            gw = nil
            wait(for: [stopDone], timeout: 5)
            XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(stopCount.withLock { $0 }, 1, "Stress iter \(iteration) must stop exactly once")
        }
    }
}
