import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

final class VerifiedDownloadTests: XCTestCase {
    func testOnlyPartialFilesProvideRangeOffsets() {
        XCTAssertEqual(VerifiedDownload.resumeOffset(staged: 0, size: 9), 0)
        XCTAssertEqual(VerifiedDownload.resumeOffset(staged: 8, size: 9), 8)
        XCTAssertEqual(VerifiedDownload.resumeOffset(staged: 9, size: 9), 0)
        XCTAssertEqual(VerifiedDownload.resumeOffset(staged: 10, size: 9), 0)
    }

    func testHashStopsBeforeWritingAnOverrunOrCancelledChunk() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try XCTUnwrap(PluginDirectory.openTrustedRoot(directory))
        let input = try VerifiedDownload.openPartial("input", in: root)
        let output = try VerifiedDownload.openPartial("output", in: root)
        try input.write(contentsOf: Data([1, 2, 3]))
        XCTAssertNil(try VerifiedDownload.hash(input, limit: 2, copyingTo: output))
        XCTAssertEqual(try output.offset(), 0)
        XCTAssertThrowsError(try VerifiedDownload.hash(input, limit: 3, copyingTo: output) {
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try output.offset(), 0)
    }

    func testVerificationRewindsAndRejectsShortLongOrCorruptFiles() throws {
        let data = Data(repeating: 0xa5, count: 1024 * 1024 + 1)
        let size = UInt64(data.count)
        let digest = DesktopAppRules.digest(data)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seekToEnd()
        let result = try XCTUnwrap(VerifiedDownload.hash(file, limit: size))
        XCTAssertEqual(result.bytes, size)
        XCTAssertEqual(result.sha256, digest)
        XCTAssertNil(try VerifiedDownload.hash(file, limit: size - 1))
        XCTAssertEqual(try VerifiedDownload.hash(file, limit: size + 1)?.bytes, size)
        for wrongSize in [size - 1, size + 1] {
            XCTAssertFalse(try DesktopArtifactStore.verify(file: file, digest: digest, size: wrongSize,
                                                          deadline: .now + .seconds(5)))
        }

        var actual: String?
        XCTAssertFalse(try DesktopArtifactStore.verify(file: file, digest: String(repeating: "0", count: 64),
                                                      size: size, deadline: .now + .seconds(5)) { actual = $0 })
        XCTAssertEqual(actual, digest)
        XCTAssertThrowsError(try DesktopArtifactStore.verify(file: file, digest: digest, size: size, deadline: .now)) {
            XCTAssertTrue($0 is DesktopArtifactStore.DownloadTimeout)
        }
    }
}
