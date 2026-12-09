import CryptoKit
import Foundation
import Security

public final class UniFiTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let hexDigits = Array("0123456789abcdef".utf8)
    private let endpoint: UniFiEndpoint
    private let certificatePin: String?
    private let session: URLSession
    private let sessionDelegate: SessionDelegate
    private let lock = NSLock()
    private var rejectedFingerprint: String?

    private final class SessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let host: String?
        private let certificatePin: String?
        private let lock = NSLock()
        private var rejectedFingerprints: [Int: String] = [:]

        init(endpoint: UniFiEndpoint, certificatePin: String?) {
            host = endpoint.url.host?.lowercased()
            self.certificatePin = certificatePin
        }

        func takeRejectedFingerprint(for taskIdentifier: Int) -> String? {
            lock.withLock { rejectedFingerprints.removeValue(forKey: taskIdentifier) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            UniFiTransport.evaluateChallenge(challenge, expectedHost: host, certificatePin: certificatePin, onReject: { fingerprint in
                self.lock.withLock { self.rejectedFingerprints[task.taskIdentifier] = fingerprint }
            }, completionHandler: completionHandler)
        }
    }

    public init(endpoint: UniFiEndpoint, certificatePin: String? = nil) {
        self.endpoint = endpoint
        self.certificatePin = certificatePin
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = 2
        let delegate = SessionDelegate(endpoint: endpoint, certificatePin: certificatePin)
        sessionDelegate = delegate
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        super.init()
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func invalidate() {
        session.invalidateAndCancel()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.evaluateChallenge(challenge, expectedHost: endpoint.url.host?.lowercased(), certificatePin: certificatePin, onReject: { fingerprint in
            self.lock.withLock { self.rejectedFingerprint = fingerprint }
        }, completionHandler: completionHandler)
    }

    private static func evaluateChallenge(_ challenge: URLAuthenticationChallenge, expectedHost: String?, certificatePin: String?,
                                          onReject: (String) -> Void,
                                          completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host.lowercased() == expectedHost,
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let fingerprint = sha256Hex(SecCertificateCopyData(certificate) as Data)
        if let certificatePin {
            if fingerprint == certificatePin { completionHandler(.useCredential, URLCredential(trust: trust)); return }
        } else if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        onReject(fingerprint)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func request(path: String, key: String, query: [URLQueryItem] = [], body: Data? = nil) async throws -> Data {
        guard !key.isEmpty, !key.contains(where: { $0.isNewline }) else { throw UniFiError.key }
        var request = URLRequest(url: endpoint.url(path: path, query: query))
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue(key, forHTTPHeaderField: "X-API-KEY")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }

        var data = Data()
        var response: URLResponse?
        for attempt in 0..<2 {
            do {
                let (receivedData, receivedResponse) = try await performTask(request)
                data = receivedData
                response = receivedResponse
                break
            } catch let error as UniFiError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt == 0, Self.isRetryableConnectionLoss(error) { continue }
                throw UniFiError.connection
            }
        }
        guard let http = response as? HTTPURLResponse else { throw UniFiError.response }
        switch http.statusCode {
        case 200..<300: break
        case 300..<400: throw UniFiError.redirected
        case 400: throw UniFiError.response
        case 401: throw UniFiError.authentication
        case 403: throw UniFiError.forbidden
        case 404, 405: throw UniFiError.unavailable
        default: throw UniFiError.connection
        }
        guard data.count <= 32_000_000 else { throw UniFiError.response }
        return data
    }

    private func performTask(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let taskHolder = LockBox<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let task = session.dataTask(with: request) { [sessionDelegate] data, response, error in
                    let rejected = taskHolder.get().flatMap { sessionDelegate.takeRejectedFingerprint(for: $0.taskIdentifier) }
                    if let error {
                        if let rejected {
                            continuation.resume(throwing: UniFiError.certificate(rejected))
                        } else if (error as NSError).domain == NSURLErrorDomain,
                                  (error as NSError).code == NSURLErrorCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                        return
                    }
                    guard let data, let response else {
                        continuation.resume(throwing: UniFiError.response)
                        return
                    }
                    continuation.resume(returning: (data, response))
                }
                taskHolder.set(task)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            taskHolder.get()?.cancel()
        }
    }

    private static func isRetryableConnectionLoss(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNetworkConnectionLost
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}

public actor UniFiClient {
    private let transport: UniFiTransport
    private let key: String
    private var modernSource: Bool?
    private var resolvedModernSiteIDs: [String: String] = [:]
    private var knownStations: [String: UniFiStation] = [:]
    private var stationsFetchedAt = Date.distantPast

    public init(endpoint: UniFiEndpoint, key: String, certificatePin: String? = nil) {
        transport = UniFiTransport(endpoint: endpoint, certificatePin: certificatePin)
        self.key = key
    }

    public nonisolated func invalidate() {
        transport.invalidate()
    }

    public func sites() async throws -> [UniFiSite] {
        try UniFiParser.sites(await transport.request(path: "api/self/sites", key: key))
    }

    public func report(site: UniFiSite, period: UniFiPeriod, now: Date = Date()) async throws -> UniFiReport {
        let window = period.window(at: now)
        let modern = try await isModern()
        let data: Data
        let targetSite: UniFiSite
        if modern {
            targetSite = try await resolveModernSite(site)
            data = try await series(schema: "wanBySite", projection: "values(rxBytes,txBytes)",
                                    site: targetSite, period: period, window: window)
        } else {
            targetSite = site
            let body = try JSONSerialization.data(withJSONObject: [
                "attrs": ["time", "wan-rx_bytes", "wan-tx_bytes"],
                "start": Int64(window.start.timeIntervalSince1970 * 1000),
                "end": Int64(window.end.timeIntervalSince1970 * 1000)
            ])
            data = try await transport.request(path: "api/s/\(site.name)/stat/report/hourly.site", key: key, body: body)
        }
        do { return try UniFiParser.report(data, modern: modern, site: targetSite, period: period, window: window) }
        catch let error as UniFiError { throw error }
        catch { throw UniFiError.response }
    }

    public func wanRate(site: UniFiSite) async throws -> Traffic {
        do { return try UniFiParser.wanRate(await transport.request(path: "api/s/\(site.name)/stat/health", key: key)) }
        catch let error as UniFiError { throw error }
        catch { throw UniFiError.response }
    }

    public func stations(site: UniFiSite, now: Date = Date()) async throws -> [String: UniFiStation] {
        if now.timeIntervalSince(stationsFetchedAt) >= 300 {
            do {
                let data = try await transport.request(path: "api/s/\(site.name)/rest/user", key: key)
                let stations = try UniFiParser.stations(data, online: false)
                knownStations = stations.reduce(into: [:]) { $0[$1.id] = $1 }
                stationsFetchedAt = now
            } catch {
                if knownStations.isEmpty {
                    if let unifiError = error as? UniFiError { throw unifiError }
                    throw UniFiError.response
                }
            }
        }
        var result = knownStations
        let data = try await transport.request(path: "api/s/\(site.name)/stat/sta", key: key)
        do {
            for station in try UniFiParser.stations(data, online: true) { result[station.id] = station }
        } catch let error as UniFiError {
            throw error
        } catch {
            throw UniFiError.response
        }
        return result
    }

    public func clients(site: UniFiSite, period: UniFiPeriod, stations: [String: UniFiStation], now: Date = Date()) async throws -> UniFiClientsReport {
        let window = period.window(at: now)
        let modern = try await isModern()
        if modern {
            let targetSite = try await resolveModernSite(site)
            let data = try await series(
                schema: "wanTrafficBySiteByClient",
                projection: "values(rxApplicationBytes,txApplicationBytes,rxOtherBytes,txOtherBytes)",
                site: targetSite, period: period, window: window
            )
            do {
                return try UniFiParser.clients([data], modern: true, site: targetSite, stations: stations, period: period, window: window)
            } catch let error as UniFiError {
                throw error
            } catch {
                throw UniFiError.response
            }
        }
        var parsedPages: [[[String: Any]]] = []
        var start = window.start
        while start < window.end {
            try Task.checkCancellation()
            let end = min(start.addingTimeInterval(86_400), window.end)
            parsedPages += try await clientPages(site: site, start: start, end: end)
            start = end
        }
        do {
            return try UniFiParser.clients(parsedPages: parsedPages, modern: false, site: site, stations: stations, period: period, window: window)
        } catch let error as UniFiError {
            throw error
        } catch {
            throw UniFiError.response
        }
    }

    private func clientPages(site: UniFiSite, start: Date, end: Date) async throws -> [[[String: Any]]] {
        let body = try JSONSerialization.data(withJSONObject: ["attrs": ["time", "rx_bytes", "tx_bytes"],
            "start": Int64(start.timeIntervalSince1970 * 1000), "end": Int64(end.timeIntervalSince1970 * 1000)])
        let data = try await transport.request(path: "api/s/\(site.name)/stat/report/hourly.user", key: key, body: body)
        let rows: [[String: Any]]
        do { rows = try UniFiParser.rows(data) }
        catch let error as UniFiError { throw error }
        catch { throw UniFiError.response }
        if rows.count < 3000 { return [rows] }
        let middle = Date(timeIntervalSince1970: floor((start.timeIntervalSince1970 + end.timeIntervalSince1970) / 7200) * 3600)
        guard middle > start, middle < end else { throw UniFiError.response }
        let first = try await clientPages(site: site, start: start, end: middle)
        return first + (try await clientPages(site: site, start: middle, end: end))
    }

    private func isModern() async throws -> Bool {
        if let modernSource { return modernSource }
        do {
            let data = try await transport.request(path: "v2/api/stats/source", key: key)
            let source = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String
            guard source == "MODERN" || source == "LEGACY" else { throw UniFiError.response }
            modernSource = source == "MODERN"
        } catch UniFiError.unavailable { modernSource = false }
        return modernSource!
    }

    // Controllers upgraded from LEGACY to MODERN switch site _id from a 24-char ObjectId to a 36-char UUID
    // while preserving the previous identifier in legacy_id. Resolve it transparently without forcing reconnect.
    private func resolveModernSite(_ site: UniFiSite) async throws -> UniFiSite {
        if let cached = resolvedModernSiteIDs[site.id] {
            return cached == site.id ? site : (try? UniFiSite(id: cached, name: site.name, displayName: site.displayName)) ?? site
        }
        if site.id.contains("-") && site.id.count == 36 {
            resolvedModernSiteIDs[site.id] = site.id
            return site
        }
        if let data = try? await transport.request(path: "api/self/sites", key: key),
           let rows = try? UniFiParser.rows(data),
           let match = rows.first(where: {
               ($0["_id"] as? String) == site.id
                   || ($0["legacy_id"] as? String) == site.id
                   || ($0["name"] as? String) == site.name
           }),
           let resolvedID = match["_id"] as? String,
           let resolvedSite = try? UniFiSite(id: resolvedID, name: site.name, displayName: site.displayName) {
            resolvedModernSiteIDs[site.id] = resolvedID
            return resolvedSite
        }
        resolvedModernSiteIDs[site.id] = site.id
        return site
    }

    private func series(schema: String, projection: String, site: UniFiSite, period: UniFiPeriod, window: DateInterval) async throws -> Data {
        try await transport.request(path: "v2/api/stats/recent/series", key: key, query: [
                URLQueryItem(name: "schema", value: schema),
                URLQueryItem(name: "period", value: period.seriesPeriod),
                URLQueryItem(name: "end", value: String(Int64(window.end.timeIntervalSince1970 * 1000))),
                URLQueryItem(name: "filter", value: "siteId.eq('\(site.id)')"),
                URLQueryItem(name: "projection", value: projection)
            ])
    }
}
