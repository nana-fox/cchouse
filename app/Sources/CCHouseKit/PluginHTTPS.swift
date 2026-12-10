import CCHCore
import Foundation

struct PluginHTTPS: Sendable {
    // Tests inject a URLProtocol while exercising the same HTTPS request and response policy.
    var testProtocol: URLProtocol.Type? = nil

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

    func index() async throws -> Data {
        try await fetch(url: PluginIndex.officialURL, limit: PluginIndex.maxBytes, file: nil, offset: 0)
    }

    func archive(_ entry: PluginIndex.Entry, file: FileHandle, offset: Int) async throws {
        _ = try await fetch(url: entry.url, limit: entry.size, file: file, offset: offset)
    }

    func desktop(url: URL, limit: Int, file: FileHandle? = nil, offset: Int = 0,
                 deadline: ContinuousClock.Instant) async throws -> Data {
        let duration = ContinuousClock.now.duration(to: deadline).components
        let remaining = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        guard remaining > 0 else { throw DesktopAppError.expired }
        return try await fetch(url: url, limit: limit, file: file, offset: offset,
                               desktop: true, timeout: remaining)
    }

    private func fetch(url: URL, limit: Int, file: FileHandle?, offset: Int,
                       desktop: Bool = false, timeout: TimeInterval = 10 * 60) async throws -> Data {
        guard Self.validURL(url.absoluteString) != nil else { throw PluginStoreError.invalidDownload }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = timeout
        if desktop { config.timeoutIntervalForRequest = timeout }
        if let testProtocol { config.protocolClasses = [testProtocol] }

        let transfer = TransferState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = Download(limit: limit, file: file, offset: offset, desktopURL: desktop ? url : nil,
                                        completion: continuation)
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: Download.request(url, offset: offset, desktop: desktop))
                transfer.start(task)
            }
        } onCancel: {
            transfer.cancel()
        }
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
        private let desktopURL: URL?
        private let completion: CheckedContinuation<Data, Error>
        private var received = 0
        private var hops = 0
        private var responseAccepted = false
        private var bytes = Data()
        private var failure: Error?

        init(limit: Int, file: FileHandle?, offset: Int, desktopURL: URL?, completion: CheckedContinuation<Data, Error>) {
            self.limit = limit
            self.file = file
            self.offset = offset
            self.desktopURL = desktopURL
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
            guard desktopURL == nil, file != nil, hops < 3, let url = request.url, PluginHTTPS.validURL(url.absoluteString) != nil,
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let rawLocation = URLComponents(string: location),
                  rawLocation.string == location,
                  PluginHTTPS.validURLPath(rawLocation.percentEncodedPath),
                  URL(string: location, relativeTo: response.url)?.absoluteURL.absoluteString == url.absoluteString else {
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
            do {
                guard failure == nil, let http = response as? HTTPURLResponse,
                      let url = http.url, PluginHTTPS.validURL(url.absoluteString) != nil,
                      desktopURL.map({ url.absoluteString == $0.absoluteString })
                          ?? (file != nil || url.absoluteString == PluginIndex.officialURL.absoluteString),
                      (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
                else { throw PluginStoreError.invalidDownload }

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
                default: throw PluginStoreError.invalidDownload
                }
                let length = http.expectedContentLength
                guard length < 0 || (file == nil ? length <= limit : length == limit - acceptedOffset) else {
                    throw PluginStoreError.invalidDownload
                }
                if acceptedOffset == 0 { try file?.truncate(atOffset: 0) }
                try file?.seek(toOffset: UInt64(acceptedOffset))
                received = acceptedOffset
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
                guard responseAccepted, data.count <= limit - received else { throw PluginStoreError.invalidDownload }
                if let file { try file.write(contentsOf: data) } else { bytes.append(data) }
                received += data.count
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            if let error = failure ?? error {
                completion.resume(throwing: error)
            } else if responseAccepted && (file == nil || received == limit) {
                completion.resume(returning: bytes)
            } else {
                completion.resume(throwing: PluginStoreError.invalidDownload)
            }
        }
    }
}
