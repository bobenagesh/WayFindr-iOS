//
//  CellularHTTPClient.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Minimal TLS HTTP/1.1 GET client over Network.framework `NWConnection` pinned
//  explicitly to Cellular (`requiredInterfaceType = .cellular`, prohibiting Wi-Fi).
//  Allows CARTO and `tile.openstreetmap.org` tiles to load over mobile data while
//  the iPhone stays connected to the offline Royal Enfield `RE_*` Wi-Fi AP.
//

import Foundation
import Network

public struct CellularHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String] // Lowercased header keys
    public let body: Data
}

public enum CellularHTTPError: Error, Sendable {
    case invalidURL
    case timeout
    case connectionFailed(String)
    case malformedResponse
    case cancelled
}

public final class CellularHTTPClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.marg.basemap.cellular.http", qos: .utility, attributes: .concurrent)

    public init() {}

    /// Executes an HTTPS GET strictly over Cellular (`NWParameters.tls`, `.cellular`, prohibiting `.wifi`).
    /// Never sends `Referer`, `Cache-Control: no-cache`, or `Pragma: no-cache`.
    public func get(
        url: URL,
        userAgent: String,
        ifNoneMatch: String? = nil,
        ifModifiedSince: String? = nil,
        timeoutSeconds: TimeInterval = 6.0
    ) async throws -> CellularHTTPResponse {
        guard let host = url.host, !host.isEmpty else { throw CellularHTTPError.invalidURL }
        let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 443)) ?? .https

        var pathWithQuery = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            pathWithQuery += "?\(query)"
        }

        // Build clean HTTP/1.1 request (NO Referer, NO Cache-Control: no-cache, NO Pragma: no-cache).
        var lines: [String] = [
            "GET \(pathWithQuery) HTTP/1.1",
            "Host: \(host)",
            "User-Agent: \(userAgent)",
            "Accept: image/png,image/*;q=0.8",
            "Connection: close"
        ]
        if let etag = ifNoneMatch, !etag.isEmpty {
            lines.append("If-None-Match: \(etag)")
        }
        if let ims = ifModifiedSince, !ims.isEmpty {
            lines.append("If-Modified-Since: \(ims)")
        }
        let rawRequest = lines.joined(separator: "\r\n") + "\r\n\r\n"
        guard let requestData = rawRequest.data(using: .utf8) else {
            throw CellularHTTPError.invalidURL
        }

        let params = NWParameters.tls
        params.requiredInterfaceType = .cellular
        params.prohibitedInterfaceTypes = [.wifi, .wiredEthernet]

        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)

        final class TransferState: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private var received = Data()
            private let continuation: CheckedContinuation<CellularHTTPResponse, Error>
            private let conn: NWConnection
            private var timer: DispatchSourceTimer?

            init(conn: NWConnection, continuation: CheckedContinuation<CellularHTTPResponse, Error>) {
                self.conn = conn
                self.continuation = continuation
            }

            func setTimer(_ t: DispatchSourceTimer) {
                lock.lock()
                if finished {
                    lock.unlock()
                    t.cancel()
                    return
                }
                timer = t
                lock.unlock()
            }

            func append(_ data: Data) {
                lock.lock()
                received.append(data)
                lock.unlock()
            }

            func snapshotData() -> Data {
                lock.lock()
                let snap = received
                lock.unlock()
                return snap
            }

            func finish(_ result: Result<CellularHTTPResponse, Error>) {
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                let t = timer
                timer = nil
                lock.unlock()
                t?.cancel()
                conn.cancel()
                continuation.resume(with: result)
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CellularHTTPResponse, Error>) in
                let state = TransferState(conn: conn, continuation: continuation)

                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    state.finish(.failure(CellularHTTPError.timeout))
                }
                state.setTimer(timer)
                timer.resume()

                @Sendable func readMore() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            state.append(data)
                        }
                        if let error {
                            let snap = state.snapshotData()
                            if !snap.isEmpty, let parsed = Self.parseHTTPResponse(snap) {
                                state.finish(.success(parsed))
                            } else {
                                state.finish(.failure(CellularHTTPError.connectionFailed(error.localizedDescription)))
                            }
                            return
                        }
                        if isComplete {
                            let snap = state.snapshotData()
                            if let parsed = Self.parseHTTPResponse(snap) {
                                state.finish(.success(parsed))
                            } else {
                                state.finish(.failure(CellularHTTPError.malformedResponse))
                            }
                            return
                        }
                        readMore()
                    }
                }

                conn.stateUpdateHandler = { connState in
                    switch connState {
                    case .ready:
                        conn.send(content: requestData, completion: .contentProcessed { sendErr in
                            if let sendErr {
                                state.finish(.failure(CellularHTTPError.connectionFailed(sendErr.localizedDescription)))
                            } else {
                                readMore()
                            }
                        })
                    case .failed(let err):
                        state.finish(.failure(CellularHTTPError.connectionFailed(err.localizedDescription)))
                    case .cancelled:
                        state.finish(.failure(CellularHTTPError.cancelled))
                    default:
                        break
                    }
                }

                conn.start(queue: queue)
            }
        } onCancel: {
            conn.cancel()
        }
    }

    // MARK: - HTTP/1.1 Parser (Content-Length & Chunked Transfer-Encoding)

    public static func parseHTTPResponse(_ raw: Data) -> CellularHTTPResponse? {
        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerRange = raw.range(of: sep) else { return nil }
        guard let headerText = String(data: raw[..<headerRange.lowerBound], encoding: .utf8) else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let statusCode = Int(parts[1]) else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        let rawBody = Data(raw[headerRange.upperBound...])
        let body: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            body = decodeChunked(rawBody)
        } else if let clStr = headers["content-length"], let cl = Int(clStr), cl >= 0, rawBody.count >= cl {
            body = Data(rawBody.prefix(cl))
        } else {
            body = rawBody
        }

        return CellularHTTPResponse(statusCode: statusCode, headers: headers, body: body)
    }

    private static func decodeChunked(_ data: Data) -> Data {
        var out = Data()
        let crlf = Data([0x0D, 0x0A])
        var cursor = data.startIndex

        while cursor < data.endIndex {
            guard let lineEnd = data[cursor...].range(of: crlf) else { break }
            let sizeStr = String(data: data[cursor..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeStr, radix: 16) else { break }
            if chunkSize == 0 { break }

            let chunkStart = lineEnd.upperBound
            guard let chunkEnd = data.index(chunkStart, offsetBy: chunkSize, limitedBy: data.endIndex) else { break }
            out.append(data[chunkStart..<chunkEnd])
            cursor = data.index(chunkEnd, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return out
    }
}
