import Darwin
import Foundation

/// Structured user-facing error representation returned by `UserErrorFormatter`.
public struct PresentedError: Equatable, Sendable {
    public let summary: String
    public let recovery: String?
    public let technicalDetail: String?

    public init(summary: String, recovery: String? = nil, technicalDetail: String? = nil) {
        self.summary = summary
        self.recovery = recovery
        self.technicalDetail = technicalDetail
    }

    /// Single user-facing string combining `summary` and optional `recovery` without raw technical dumps.
    public var userMessage: String {
        guard let recovery, !recovery.isEmpty else { return summary }
        return "\(summary)\n\(recovery)"
    }
}

/// Centralized user-facing error boundary shared across core and UI layers.
/// Never surfaces raw `NSError` domains, English system strings, `snake_case` helper codes,
/// or Swift enum/struct dumps as primary copy; raw details stay in `technicalDetail`.
public enum UserErrorFormatter {
    public static let fallbackSummary = "操作未能完成，请重试或导出诊断包查看详情"

    public static func present(_ error: Error) -> PresentedError {
        if let failure = error as? NetHelperFailure {
            return presentNetHelper(failure)
        }
        if let probeError = error as? ProxyProbe.ProbeError {
            return presentProbe(probeError)
        }
        if let backupError = error as? BackupContainer.Error {
            return PresentedError(summary: backupError.description)
        }
        if let refusal = error as? DataLayout.Refusal {
            return PresentedError(summary: refusal.description)
        }
        if let secretError = error as? FileSecretStore.Failure {
            return PresentedError(summary: secretError.description)
        }
        if let samePath = error as? SamePathPolicy.Issue {
            return PresentedError(summary: samePath.description)
        }
        if let parse = error as? NodeParseError {
            return PresentedError(summary: parse.description)
        }
        if let alias = error as? FolderPolicy.AliasError {
            return PresentedError(summary: alias.description)
        }
        if let activation = error as? PluginHostActivation.Failure {
            return PresentedError(summary: activation.description)
        }
        if let posix = error as? FileOps.POSIXError {
            return presentPOSIX(code: posix.code, technicalDetail: posix.description)
        }
        if let posix = error as? Foundation.POSIXError {
            return presentPOSIX(code: posix.code.rawValue, technicalDetail: String(describing: posix))
        }
        if let urlError = error as? URLError {
            return presentURL(urlError)
        }
        if error is DecodingError || error is EncodingError {
            return PresentedError(summary: "数据格式无法识别或已损坏", technicalDetail: String(describing: error))
        }
        if error is CancellationError {
            return PresentedError(summary: "操作已取消")
        }

        // Check domain-authored Swift errors that provide clean Chinese prose via CustomStringConvertible
        // or LocalizedError before falling into generic NSError mapping.
        if !(type(of: error) is NSError.Type) {
            let text = String(describing: error).trimmingCharacters(in: .whitespacesAndNewlines)
            if isSafeUserText(text) {
                return PresentedError(summary: text)
            }
            if let localized = (error as? LocalizedError)?.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
               isSafeUserText(localized) {
                return PresentedError(summary: localized)
            }
        }

        let ns = error as NSError
        if let mapped = presentNSError(ns) {
            return mapped
        }
        return PresentedError(summary: fallbackSummary, technicalDetail: String(describing: error))
    }

    public static func message(_ error: Error) -> String {
        present(error).userMessage
    }

    public static func summary(_ error: Error) -> String {
        present(error).summary
    }

    public static func prefixed(_ prefix: String, _ error: Error) -> String {
        let body = message(error)
        if body.hasPrefix(prefix) { return body }
        return "\(prefix)：\(body)"
    }

    private static func presentNetHelper(_ failure: NetHelperFailure) -> PresentedError {
        let headline = failure.message.isEmpty ? failure.title : "\(failure.title)：\(failure.message)"
        let recovery: String? = if let hint = failure.hint, !failure.message.contains(hint) { hint } else { nil }
        return PresentedError(summary: headline, recovery: recovery, technicalDetail: failure.code)
    }

    private static func presentProbe(_ error: ProxyProbe.ProbeError) -> PresentedError {
        switch error {
        case .nethelper(let failure):
            return presentNetHelper(failure)
        case .notIPv4, .timeout, .helperMissing:
            return PresentedError(summary: error.description)
        case .helper(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if isSafeUserText(trimmed) {
                return PresentedError(summary: "出口检测失败：\(trimmed)")
            }
            return PresentedError(summary: "出口检测失败，请重试", technicalDetail: detail)
        }
    }

    private static func presentPOSIX(code: Int32, technicalDetail: String) -> PresentedError {
        switch code {
        case ENOSPC:
            return PresentedError(summary: "磁盘空间不足", recovery: "请释放一些可用空间后重试。", technicalDetail: technicalDetail)
        case EACCES, EPERM:
            return PresentedError(summary: "权限不足，无法访问所需文件或目录", recovery: "请检查文件夹权限或系统安全设置后重试。", technicalDetail: technicalDetail)
        case ENOENT:
            return PresentedError(summary: "找不到所需的文件或目录", recovery: "请确认目标位置未被移动或删除后重试。", technicalDetail: technicalDetail)
        case EROFS:
            return PresentedError(summary: "目标位置处于只读状态，无法写入", technicalDetail: technicalDetail)
        case EEXIST:
            return PresentedError(summary: "目标位置已存在同名文件或目录", technicalDetail: technicalDetail)
        case EMFILE, ENFILE:
            return PresentedError(summary: "系统打开的文件数量已达上限", recovery: "请关闭部分窗口或重启应用后重试。", technicalDetail: technicalDetail)
        case ETIMEDOUT:
            return PresentedError(summary: "操作超时，请稍后重试", technicalDetail: technicalDetail)
        default:
            return PresentedError(summary: fallbackSummary, technicalDetail: technicalDetail)
        }
    }

    private static func presentURL(_ error: URLError) -> PresentedError {
        let detail = "\(error.code.rawValue): \(error.localizedDescription)"
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            return PresentedError(summary: "网络连接已断开，请检查网络后重试", technicalDetail: detail)
        case .timedOut:
            return PresentedError(summary: "网络请求超时，请稍后重试", technicalDetail: detail)
        case .cannotFindHost, .dnsLookupFailed:
            return PresentedError(summary: "无法解析服务器地址，请检查网络设置后重试", technicalDetail: detail)
        case .cannotConnectToHost:
            return PresentedError(summary: "无法连接到服务器，请稍后重试", technicalDetail: detail)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return PresentedError(summary: "安全连接校验失败，请检查系统时间或网络环境后重试", technicalDetail: detail)
        case .cancelled:
            return PresentedError(summary: "操作已取消", technicalDetail: detail)
        default:
            return PresentedError(summary: "网络请求未能完成，请稍后重试", technicalDetail: detail)
        }
    }

    private static func presentNSError(_ ns: NSError) -> PresentedError? {
        let detail = "\(ns.domain) (\(ns.code)): \(ns.localizedDescription)"
        if ns.domain == NSPOSIXErrorDomain {
            return presentPOSIX(code: Int32(ns.code), technicalDetail: detail)
        }
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case NSFileWriteOutOfSpaceError:
                return PresentedError(summary: "磁盘空间不足", recovery: "请释放一些可用空间后重试。", technicalDetail: detail)
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
                return PresentedError(summary: "权限不足，无法访问所需文件或目录", recovery: "请检查文件夹权限或系统安全设置后重试。", technicalDetail: detail)
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError:
                return PresentedError(summary: "找不到所需的文件或目录", recovery: "请确认目标位置未被移动或删除后重试。", technicalDetail: detail)
            case NSFileWriteVolumeReadOnlyError:
                return PresentedError(summary: "目标位置处于只读状态，无法写入", technicalDetail: detail)
            case NSFileWriteFileExistsError:
                return PresentedError(summary: "目标位置已存在同名文件或目录", technicalDetail: detail)
            case NSUserCancelledError:
                return PresentedError(summary: "操作已取消", technicalDetail: detail)
            default:
                break
            }
        }
        if ns.domain == "VZErrorDomain" {
            return PresentedError(summary: "账号环境启动或运行异常", recovery: "请重试或重启账号；若反复出现，请导出诊断包查看详情。", technicalDetail: detail)
        }
        if ns.domain == NSURLErrorDomain {
            return presentURL(URLError(URLError.Code(rawValue: ns.code)))
        }
        if let explicit = ns.userInfo[NSLocalizedDescriptionKey] as? String {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            if isSafeUserText(trimmed) {
                return PresentedError(summary: trimmed, technicalDetail: detail)
            }
        }
        return nil
    }

    /// Accepts curated Chinese prose while rejecting raw `NSError` dumps, English system messages,
    /// and unformatted Swift type descriptions.
    private static func isSafeUserText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let forbiddenFragments = [
            "Error Domain=",
            "NSCocoaErrorDomain",
            "NSPOSIXErrorDomain",
            "NSURLErrorDomain",
            "NSOSStatusErrorDomain",
            "VZErrorDomain",
            "The operation couldn't be completed",
            "The operation couldn’t be completed",
            "未能完成操作。",
            "(unknown context at ",
            "typeMismatch(",
            "keyNotFound(",
            "valueNotFound(",
            "dataCorrupted(",
        ]
        for fragment in forbiddenFragments where text.contains(fragment) {
            return false
        }
        if text.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\("#, options: .regularExpression) != nil {
            return false
        }
        return text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
    }
}
