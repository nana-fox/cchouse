import Foundation

/// Bounded retry policy for transient host-side `URLError` transport failures (such as TLS handshake drops
/// or mid-stream disconnects). Never retries cancellations, HTTP status errors, or verification errors.
enum TransientNetworkRetry {
    static let defaultDelays: [Duration] = [.seconds(1), .seconds(3)]

    static let retryableURLErrorCodes: Set<URLError.Code> = [
        .timedOut,
        .networkConnectionLost,
        .secureConnectionFailed,
        .cannotConnectToHost,
        .cannotFindHost,
        .notConnectedToInternet,
        .dnsLookupFailed,
        .cannotLoadFromNetwork,
    ]

    static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            return retryableURLErrorCodes.contains(urlError.code)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return retryableURLErrorCodes.contains(URLError.Code(rawValue: nsError.code))
        }
        return false
    }

    static func run<T>(delays: [Duration] = defaultDelays,
                       beforeRetry: (() throws -> Void)? = nil,
                       operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                try Task.checkCancellation()
                guard attempt < delays.count, isTransient(error) else { throw error }
                try beforeRetry?()
                let delay = delays[attempt]
                attempt += 1
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
            }
        }
    }
}
