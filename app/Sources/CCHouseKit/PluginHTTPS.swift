import CCHCore
import Foundation

struct PluginHTTPS: Sendable {
    // Tests inject a URLProtocol while exercising the same HTTPS request and response policy.
    var testProtocol: URLProtocol.Type? = nil

    var desktopRequestTimeout: TimeInterval = 45

    struct Diagnostics {
        var status: Int?
        var declaredLength: Int64?
        var received = 0
        var reason = "response"
        var usedFallbackFile = false
    }

    private typealias Completion = CheckedContinuation<(Result<Data, Error>, Diagnostics), Never>

    static func validURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 2048, raw.hasPrefix("https://"),
              raw.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
              let components = URLComponents(string: raw), components.scheme == "https",
              let host = components.percentEncodedHost, !host.isEmpty, host == host.lowercased(),
              !host.contains("%"), components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil, validURLPath(components.percentEncodedPath),
              let url = URL(string: raw, encodingInvalidCharacters: false), url.absoluteString == raw else { return nil }

        // URLComponents can drop an empty port or userinfo while parsing authority.
        let authority = raw.dropFirst("https://".count).prefix { $0 != "/" && $0 != "?" }
        return authority == host ? url : nil
    }

    private static func validURLPath(_ raw: String) -> Bool {
        guard let decoded = raw.removingPercentEncoding,
              !decoded.utf8.contains(92), !decoded.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control
              }) else { return false }
        return !decoded.utf8.split(separator: 47).contains { $0.elementsEqual([46]) || $0.elementsEqual([46, 46]) }
    }

    func index(url: URL = PluginIndex.officialURL) async throws -> Data {
        try await fetch(url: url, limit: PluginIndex.maxBytes, file: nil, offset: 0, expectedURL: url)
    }

    func icon(url: URL, size: Int64, timeout: TimeInterval = 15) async throws -> Data {
        guard (1...IndexIconRef.maxBytes).contains(size) else { throw PluginStoreError.invalidDownload }
        return try await fetch(url: url, limit: Int(size), file: nil, offset: 0,
                               timeout: timeout, requestTimeout: timeout, expectedURL: url)
    }

    @discardableResult
    func archive(_ entry: PluginIndex.Entry, file: FileHandle, offset: Int,
                 fallbackFile: (@Sendable () throws -> FileHandle)? = nil) async throws -> Bool {
        var usedFallback = false
        _ = try await fetch(url: entry.url, limit: entry.size, file: file, offset: offset,
                            fallbackFile: fallbackFile) { info in
            usedFallback = info.usedFallbackFile
        }
        return usedFallback
    }

    func desktop(url: URL, limit: Int, file: FileHandle? = nil, offset: Int = 0,
                 deadline: ContinuousClock.Instant?, report: (Diagnostics) -> Void = { _ in }) async throws -> Data {
        let remaining: TimeInterval?
        if let deadline {
            let duration = ContinuousClock.now.duration(to: deadline).components
            let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            guard seconds > 0 else { throw DesktopArtifactStore.DownloadTimeout() }
            remaining = seconds
        } else {
            guard file != nil else { throw DesktopArtifactStore.DownloadTimeout() }
            remaining = nil
        }
        return try await fetch(url: url, limit: limit, file: file, offset: offset,
                               desktop: true, timeout: remaining, expectedURL: url, report: report)
    }

    func configuration(desktop: Bool, timeout: TimeInterval?, requestTimeout: TimeInterval? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let timeout { config.timeoutIntervalForResource = timeout }
        if let requestTimeout {
            config.timeoutIntervalForRequest = min(config.timeoutIntervalForResource, requestTimeout)
        } else if desktop {
            config.timeoutIntervalForRequest = min(config.timeoutIntervalForResource, desktopRequestTimeout)
        }
        if let testProtocol { config.protocolClasses = [testProtocol] }
        return config
    }

    private func fetch(url: URL, limit: Int, file: FileHandle?, offset: Int,
                       desktop: Bool = false, timeout: TimeInterval? = 10 * 60,
                       requestTimeout: TimeInterval? = nil, expectedURL: URL? = nil,
                       fallbackFile: (@Sendable () throws -> FileHandle)? = nil,
                       report: (Diagnostics) -> Void = { _ in }) async throws -> Data {
        guard Self.validURL(url.absoluteString) != nil else { throw PluginStoreError.invalidDownload }
        let config = configuration(desktop: desktop, timeout: timeout, requestTimeout: requestTimeout)
        let transfer = TransferState()
        let (result, diagnostics) = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let delegate = Download(limit: limit, file: file, offset: offset,
                                        expectedURL: expectedURL, fallbackFile: fallbackFile,
                                        completion: continuation)
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                var request = Download.request(url, offset: offset, desktop: desktop)
                if desktop || requestTimeout != nil { request.timeoutInterval = config.timeoutIntervalForRequest }
                let task = session.dataTask(with: request)
                transfer.start(task)
            }
        } onCancel: {
            transfer.cancel()
        }
        report(diagnostics)
        return try result.get()
    }

    private final class TransferState: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false

        func start(_ task: URLSessionTask) {
            lock.withLock {
                self.task = task
                if cancelled { task.cancel() } else { task.resume() }
            }
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                task?.cancel()
            }
        }
    }

    /// The session's serial delegate queue owns all transfer state and the file until completion.
    private final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private let file: FileHandle?
        private let offset: Int
        private let expectedURL: URL?
        private let fallbackFile: (@Sendable () throws -> FileHandle)?
        private let completion: Completion
        private var activeFile: FileHandle?
        private var diagnostics = Diagnostics()
        private var hops = 0
        private var responseAccepted = false
        private var bytes = Data()
        private var failure: Error?

        init(limit: Int, file: FileHandle?, offset: Int, expectedURL: URL?,
             fallbackFile: (@Sendable () throws -> FileHandle)? = nil, completion: Completion) {
            self.limit = limit
            self.file = file
            self.offset = offset
            self.expectedURL = expectedURL
            self.fallbackFile = fallbackFile
            self.completion = completion
        }

        static func request(_ url: URL, offset: Int, desktop: Bool = false) -> URLRequest {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpShouldHandleCookies = false
            request.setValue(desktop ? "" : "cchouse", forHTTPHeaderField: "User-Agent")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
            return request
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard expectedURL == nil, file != nil, hops < 3, let url = request.url, PluginHTTPS.validURL(url.absoluteString) != nil,
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let rawLocation = URLComponents(string: location),
                  rawLocation.string == location,
                  PluginHTTPS.validURLPath(rawLocation.percentEncodedPath),
                  URL(string: location, relativeTo: response.url)?.absoluteURL.absoluteString == url.absoluteString else {
                diagnostics.status = response.statusCode
                diagnostics.reason = "redirect"
                failure = PluginStoreError.invalidDownload
                completionHandler(nil)
                task.cancel()
                return
            }
            hops += 1
            completionHandler(Self.request(url, offset: offset))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard failure == nil else { completionHandler(.cancel); return }
            diagnostics.status = (response as? HTTPURLResponse)?.statusCode
            do {
                guard let http = response as? HTTPURLResponse,
                      let url = http.url, PluginHTTPS.validURL(url.absoluteString) != nil,
                      expectedURL.map({ url.absoluteString == $0.absoluteString }) ?? (file != nil)
                else { throw PluginStoreError.invalidDownload }
                diagnostics.reason = "encoding"
                guard (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
                else { throw PluginStoreError.invalidDownload }

                diagnostics.reason = "range"
                let acceptedOffset: Int
                switch http.statusCode {
                case 200:
                    guard http.value(forHTTPHeaderField: "Content-Range") == nil else {
                        throw PluginStoreError.invalidDownload
                    }
                    acceptedOffset = 0
                case 206 where file != nil && offset > 0:
                    guard http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(limit - 1)/\(limit)"
                    else { throw PluginStoreError.invalidDownload }
                    acceptedOffset = offset
                default:
                    diagnostics.reason = "status"
                    throw PluginStoreError.invalidDownload
                }
                diagnostics.reason = "length"
                let length = http.expectedContentLength
                if length >= 0 { diagnostics.declaredLength = length }
                guard length < 0 || (file == nil ? length <= limit : length == limit - acceptedOffset) else {
                    throw PluginStoreError.invalidDownload
                }
                diagnostics.reason = "write"
                if acceptedOffset == 0, offset > 0, let fallbackFile {
                    let target = try fallbackFile()
                    try target.truncate(atOffset: 0)
                    try target.seek(toOffset: 0)
                    activeFile = target
                    diagnostics.usedFallbackFile = true
                } else {
                    if acceptedOffset == 0 { try file?.truncate(atOffset: 0) }
                    try file?.seek(toOffset: UInt64(acceptedOffset))
                    activeFile = file
                }
                diagnostics.received = acceptedOffset
                responseAccepted = true
                completionHandler(.allow)
            } catch {
                failure = error
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            do {
                guard responseAccepted, data.count <= limit - diagnostics.received else {
                    diagnostics.reason = "bodySize"
                    throw PluginStoreError.invalidDownload
                }
                if let activeFile { try activeFile.write(contentsOf: data) } else { bytes.append(data) }
                diagnostics.received += data.count
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            let result: Result<Data, Error>
            if let failure {
                result = .failure(failure)
            } else if let error {
                diagnostics.reason = "transport"
                result = .failure(error)
            } else if responseAccepted && (file == nil || diagnostics.received == limit) {
                diagnostics.reason = "complete"
                result = .success(bytes)
            } else {
                diagnostics.reason = "incomplete"
                result = .failure(PluginStoreError.invalidDownload)
            }
            completion.resume(returning: (result, diagnostics))
        }
    }
}
