import Foundation
import XCTest
@testable import CCHCore

final class UserErrorFormatterTests: XCTestCase {
    private enum OpaqueSwiftError: Error {
        case internalThing(secret: String)
    }

    func testNSErrorAndSystemErrorsNeverLeakRawDomainOrEnglish() {
        let nsErr = NSError(domain: "VZErrorDomain", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "The operation couldn't be completed. (VZErrorDomain error 2.)"
        ])
        let presented = UserErrorFormatter.present(nsErr)
        XCTAssertFalse(presented.userMessage.contains("VZErrorDomain"))
        XCTAssertFalse(presented.userMessage.contains("Error Domain"))
        XCTAssertFalse(presented.userMessage.contains("couldn't be completed"))
        XCTAssertNotNil(presented.technicalDetail)

        let noSpace = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        XCTAssertTrue(UserErrorFormatter.message(noSpace).contains("磁盘空间不足"))

        let denied = FileOps.POSIXError(op: "open", code: EACCES)
        let deniedPresented = UserErrorFormatter.present(denied)
        XCTAssertTrue(deniedPresented.summary.contains("权限不足"))
        XCTAssertFalse(deniedPresented.userMessage.contains("Permission denied"))
        XCTAssertEqual(deniedPresented.technicalDetail, denied.description)

        let urlTimeout = URLError(.timedOut)
        XCTAssertTrue(UserErrorFormatter.message(urlTimeout).contains("超时"))
        XCTAssertFalse(UserErrorFormatter.message(urlTimeout).contains("NSURLErrorDomain"))
    }

    func testOpaqueSwiftAndDecodingErrorsUseFallbackWithoutLeakingSecrets() {
        let sentinel = "SECRET_LEAK_TOKEN_98765"
        let opaque = UserErrorFormatter.present(OpaqueSwiftError.internalThing(secret: sentinel))
        XCTAssertEqual(opaque.summary, UserErrorFormatter.fallbackSummary)
        XCTAssertFalse(opaque.userMessage.contains(sentinel))
        XCTAssertFalse(opaque.userMessage.contains("internalThing"))

        struct Payload: Decodable { let count: Int }
        do {
            _ = try JSONDecoder().decode(Payload.self, from: Data(#"{"count":"\#(sentinel)"}"#.utf8))
            XCTFail("expected decode failure")
        } catch {
            let p = UserErrorFormatter.present(error)
            XCTAssertFalse(p.userMessage.contains(sentinel))
            XCTAssertFalse(p.userMessage.contains("typeMismatch"))
            XCTAssertTrue(p.summary.contains("格式"))
        }
    }

    func testNetHelperFailureOmitsSnakeCaseCodeFromUserMessageAndPreservesTechnicalDetail() {
        let failure = NetHelperFailure(stderr: Data(#"{"error_code":"upstream_connect_failed","message":"无法经此网络连接远端，请检查网络地址、端口、中转网络和这台 Mac 的网络设置。"}"#.utf8))
        XCTAssertEqual(failure.code, "upstream_connect_failed")
        XCTAssertFalse(failure.description.contains("upstream_connect_failed"))
        XCTAssertTrue(failure.description.contains("连接网络失败"))

        let presented = UserErrorFormatter.present(failure)
        XCTAssertFalse(presented.userMessage.contains("upstream_connect_failed"))
        XCTAssertEqual(presented.technicalDetail, "upstream_connect_failed")
    }

    func testPrefixedAvoidsDuplicatingPrefix() {
        let err = SamePathPolicy.Issue.unsupportedPath("/tmp/foo")
        XCTAssertTrue(err.description.contains("「沿用 Mac 路径」"))
        XCTAssertFalse(err.description.contains("Mac 同路径"))
        let msg = UserErrorFormatter.prefixed("操作失败", err)
        XCTAssertTrue(msg.hasPrefix("操作失败："))
        XCTAssertTrue(msg.contains("「沿用 Mac 路径」"))
    }

    func testMicroCopyPolishResetLabelAndNodeURI() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // Exact 2 hours should not say "2 小时 0 分后重置".
        XCTAssertEqual(Fmt.resetLabel("1800007200", now: now), "2 小时后重置")
        XCTAssertEqual(Fmt.resetLabel("1800007500", now: now), "2 小时 5 分后重置")
        XCTAssertTrue(NodeParseError.subscriptionOrWebpage.description.contains("vmess://"))
    }
}
