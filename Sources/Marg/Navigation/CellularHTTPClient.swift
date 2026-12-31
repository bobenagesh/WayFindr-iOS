//
//  CellularHTTPClient.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Shared cellular-pinned HTTP/1.1 transport using Network.framework NWConnection.
//  Forces requests over mobile data even when joined to the offline Tripper Dash RE_* Wi-Fi AP.
//

import Foundation
import Network

public struct CellularHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String] // lowercased keys
    public let body: Data
    public let finalURL: URL

    public init(statusCode: Int, headers: [String: String], body: Data, finalURL: URL) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.finalURL = finalURL
    }
}

public enum CellularHTTPError: LocalizedError, Sendable {
    case invalidURL
    case timeout
    case cancelled
    case badHeaders
    case incompleteResponse
    case tooManyRedirects
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "invalid_url"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .badHeaders: return "bad_headers"
        case .incompleteResponse: return "incomplete_response"
        case .tooManyRedirects: return "too_many_redirects"
        case .network(let msg): return msg
        }
    }
}

public final class CellularHTTPRequest: @unchecked Sendable {
    private let onCancel: () -> Void
    private let lock = NSLock()
    private var cancelled = false

    public init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        lock.unlock()
        onCancel()
    }
}

public final class CellularHTTPClient: @unchecked Sendable {
    public static let shared = CellularHTTPClient()

    private let queue = DispatchQueue(label: "com.saarathi.http.cellular", qos: .utility)

    public init() {}

    @discardableResult
    public func perform(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 5.0,
        maxRedirects: Int = 2,
        completion: @escaping @Sendable (Result<CellularHTTPResponse, CellularHTTPError>) -> Void
    ) -> CellularHTTPRequest {
        let task = CellularHTTPFetch(
            url: url,
            method: method.uppercased(),
            headers: headers,
            body: body,
            timeout: timeout,
            maxRedirects: maxRedirects,
            queue: queue,
            completion: completion
        )
        queue.async {
            task.start()
        }
        return CellularHTTPRequest { [weak queue] in
            queue?.async {
                task.cancel()
            }
        }
    }

    public func send(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 5.0,
        maxRedirects: Int = 2
    ) async throws -> CellularHTTPResponse {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var request: CellularHTTPRequest?
            private var isCancelled = false

            func set(_ req: CellularHTTPRequest) {
                lock.lock()
                if isCancelled {
                    lock.unlock()
                    req.cancel()
                    return
                }
                request = req
                lock.unlock()
            }

            func cancel() {
                lock.lock()
                isCancelled = true
                let req = request
                lock.unlock()
                req?.cancel()
            }
        }

        let box = Box()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let req = perform(
                    url: url,
                    method: method,
                    headers: headers,
                    body: body,
                    timeout: timeout,
                    maxRedirects: maxRedirects
                ) { result in
                    switch result {
                    case .success(let response):
                        continuation.resume(returning: response)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
                box.set(req)
            }
        } onCancel: {
            box.cancel()
        }
    }

    // MARK: - Testable HTTP/1.1 Parser

    public enum ParseOutcome: Equatable, Sendable {
        case needMore
        case complete(statusCode: Int, headers: [String: String], body: Data)
        case invalidHeaders
    }

    public static let headerSeparator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    public static let crlf = Data([0x0D, 0x0A])

    public static func evaluateHTTPBuffer(_ received: Data, eof: Bool) -> ParseOutcome {
        guard let sepRange = received.range(of: headerSeparator) else {
            return received.count > 32_768 ? .invalidHeaders : .needMore
        }

        let headerData = Data(received[..<sepRange.lowerBound])
        guard let headerString = String(data: headerData, encoding: .isoLatin1) else {
            return .invalidHeaders
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            return .invalidHeaders
        }

        let parts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            return .invalidHeaders
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        // RFC 7230: 204/304 responses carry no body
        if statusCode == 204 || statusCode == 304 {
            return .complete(statusCode: statusCode, headers: headers, body: Data())
        }

        let bodyStart = sepRange.upperBound
        let bodyCount = received.count - bodyStart

        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            switch decodeChunked(Data(received[bodyStart...])) {
            case .complete(let decoded):
                return .complete(statusCode: statusCode, headers: headers, body: decoded)
            case .invalid:
                return .invalidHeaders
            case .needMore:
                return .needMore
            }
        }

        if let clString = headers["content-length"], let contentLength = Int(clString), contentLength >= 0 {
            if bodyCount >= contentLength {
                let end = bodyStart + contentLength
                return .complete(
                    statusCode: statusCode,
                    headers: headers,
                    body: Data(received[bodyStart..<end])
                )
            }
            return .needMore
        }

        if eof {
            return .complete(statusCode: statusCode, headers: headers, body: Data(received[bodyStart...]))
        }
        return .needMore
    }

    private enum ChunkResult {
        case needMore
        case complete(Data)
        case invalid
    }

    private static func decodeChunked(_ data: Data) -> ChunkResult {
        var output = Data()
        var pos = data.startIndex

        while true {
            guard let lineEnd = data[pos...].range(of: crlf) else { return .needMore }
            guard let sizeLine = String(data: data[pos..<lineEnd.lowerBound], encoding: .ascii) else {
                return .invalid
            }
            let hex = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hex, radix: 16), chunkSize >= 0, chunkSize <= 10 * 1024 * 1024 else {
                return .invalid
            }
            pos = lineEnd.upperBound

            if chunkSize == 0 {
                if data[pos...].starts(with: crlf) { return .complete(output) }
                if data[pos...].range(of: headerSeparator) != nil { return .complete(output) }
                return .needMore
            }

            guard data.endIndex - pos >= chunkSize + 2 else { return .needMore }
            output.append(data[pos..<(pos + chunkSize)])
            pos += chunkSize
            guard data[pos..<(pos + 2)] == crlf else { return .invalid }
            pos += 2
        }
    }
}

private final class CellularHTTPFetch: @unchecked Sendable {
    private let initialURL: URL
    private let initialMethod: String
    private let initialHeaders: [String: String]
    private let initialBody: Data?
    private let timeout: TimeInterval
    private let maxRedirects: Int
    private let queue: DispatchQueue
    private let completion: @Sendable (Result<CellularHTTPResponse, CellularHTTPError>) -> Void

    private var connection: NWConnection?
    private var timeoutWork: DispatchWorkItem?
    private var received = Data()
    private var didSendRequest = false
    private var isFinished = false

    init(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        maxRedirects: Int,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<CellularHTTPResponse, CellularHTTPError>) -> Void
    ) {
        self.initialURL = url
        self.initialMethod = method
        self.initialHeaders = headers
        self.initialBody = body
        self.timeout = timeout
        self.maxRedirects = maxRedirects
        self.queue = queue
        self.completion = completion
    }

    func start() {
        beginRequest(url: initialURL, method: initialMethod, body: initialBody, redirectsLeft: maxRedirects)
    }

    func cancel() {
        finish(.failure(.cancelled))
    }

    private func beginRequest(url: URL, method: String, body: Data?, redirectsLeft: Int) {
        guard !isFinished else { return }

        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host,
              let portValue = UInt16(exactly: comps.port ?? (scheme == "https" ? 443 : 80)),
              let port = NWEndpoint.Port(rawValue: portValue) else {
            finish(.failure(.invalidURL))
            return
        }

        teardownTransportOnly()
        received.removeAll(keepingCapacity: true)
        didSendRequest = false

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(1, Int(ceil(timeout)))
        tcpOptions.noDelay = true

        let params: NWParameters = (scheme == "https")
            ? NWParameters(tls: NWProtocolTLS.Options(), tcp: tcpOptions)
            : NWParameters(tls: nil, tcp: tcpOptions)

        params.requiredInterfaceType = .cellular
        params.prohibitedInterfaceTypes = [.wifi]
        params.preferNoProxies = true

        let path = comps.percentEncodedPath.isEmpty ? "/" : comps.percentEncodedPath
        let target = comps.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
        let isDefaultPort = (scheme == "https" && portValue == 443) || (scheme == "http" && portValue == 80)
        let hostHeader = isDefaultPort ? host : "\(host):\(portValue)"

        var requestLines: [String] = [
            "\(method) \(target) HTTP/1.1",
            "Host: \(hostHeader)",
            "Connection: close"
        ]

        var hasContentLength = false
        for (k, v) in initialHeaders {
            let lower = k.lowercased()
            if lower == "host" || lower == "connection" || lower == "accept-encoding" { continue }
            if lower == "content-length" { hasContentLength = true }
            requestLines.append("\(k): \(v)")
        }
        if let body, !body.isEmpty, !hasContentLength {
            requestLines.append("Content-Length: \(body.count)")
        }

        let requestData: Data = {
            var data = Data((requestLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            if let body, !body.isEmpty {
                data.append(body)
            }
            return data
        }()

        let work = DispatchWorkItem { [weak self] in
            self?.finish(.failure(.timeout))
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)

        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isFinished else { return }
            switch state {
            case .ready:
                guard !self.didSendRequest else { return }
                self.didSendRequest = true
                conn.send(content: requestData, completion: .contentProcessed { [weak self] error in
                    guard let self, !self.isFinished else { return }
                    if let error {
                        self.finish(.failure(.network(error.localizedDescription)))
                        return
                    }
                    self.receiveLoop(url: url, method: method, body: body, redirectsLeft: redirectsLeft)
                })
            case .failed(let error):
                self.finish(.failure(.network(error.localizedDescription)))
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func receiveLoop(url: URL, method: String, body: Data?, redirectsLeft: Int) {
        guard let conn = connection, !isFinished else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isFinished else { return }
            if let data, !data.isEmpty {
                self.received.append(data)
            }

            switch CellularHTTPClient.evaluateHTTPBuffer(self.received, eof: isComplete || error != nil) {
            case .needMore:
                if isComplete {
                    self.finish(.failure(.incompleteResponse))
                } else if let error {
                    self.finish(.failure(.network(error.localizedDescription)))
                } else {
                    self.receiveLoop(url: url, method: method, body: body, redirectsLeft: redirectsLeft)
                }

            case .invalidHeaders:
                self.finish(.failure(.badHeaders))

            case .complete(let statusCode, let headers, let responseBody):
                if [301, 302, 303, 307, 308].contains(statusCode),
                   let location = headers["location"],
                   let nextURL = URL(string: location, relativeTo: url)?.absoluteURL {
                    guard redirectsLeft > 0 else {
                        self.finish(.failure(.tooManyRedirects))
                        return
                    }
                    let nextMethod = (statusCode == 303 || (statusCode == 301 || statusCode == 302) && method == "POST")
                        ? "GET" : method
                    let nextBody = (nextMethod == "GET") ? nil : body
                    self.beginRequest(url: nextURL, method: nextMethod, body: nextBody, redirectsLeft: redirectsLeft - 1)
                } else {
                    self.finish(.success(CellularHTTPResponse(
                        statusCode: statusCode,
                        headers: headers,
                        body: responseBody,
                        finalURL: url
                    )))
                }
            }
        }
    }

    private func finish(_ result: Result<CellularHTTPResponse, CellularHTTPError>) {
        guard !isFinished else { return }
        isFinished = true
        teardownTransportOnly()
        completion(result)
    }

    private func teardownTransportOnly() {
        timeoutWork?.cancel()
        timeoutWork = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }
}
