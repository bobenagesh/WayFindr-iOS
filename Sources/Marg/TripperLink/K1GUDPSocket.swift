//
//  K1GUDPSocket.swift
//  Marg (Saarathi — Royal Enfield Tripper Dash & Apple CarPlay Companion)
//
//  Stage 3: Hardened POSIX BSD Unicast UDP Control Socket (0.0.0.0:2002 <-> 192.168.1.1:2000)
//  - Direct unicast avoids restricted multicast entitlement (works on both free sideload & TestFlight)
//  - Unconditional Darwin.close(fd) inside DispatchSource cancel handler prevents socket leaks
//  - Strict 192.168.1.1 source-IP anti-spoofing filter
//

import Darwin
import Foundation

public final class K1GUDPSocket: @unchecked Sendable {
    private let ioQueue = DispatchQueue(label: "com.marg.tripper.k1g.udp", qos: .userInitiated)
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var destAddr = sockaddr_in()
    private var expectedSourceIP: in_addr_t = 0
    private var packetHandler: (@Sendable (Data) -> Void)?
    private var lastDashIPv4: String = K1GConstants.dashIPv4
    private var lastTxPort: UInt16 = K1GConstants.txPort
    private var lastRxPort: UInt16 = K1GConstants.rxPort
    private var isOpen: Bool = false

    public init() {}

    deinit {
        close()
    }

    public func open(
        dashIPv4: String = K1GConstants.dashIPv4,
        txPort: UInt16 = K1GConstants.txPort,
        rxPort: UInt16 = K1GConstants.rxPort,
        onPacket: @escaping @Sendable (Data) -> Void
    ) throws {
        var openError: Error?
        ioQueue.sync {
            closeLocked()

            self.lastDashIPv4 = dashIPv4
            self.lastTxPort = txPort
            self.lastRxPort = rxPort
            self.packetHandler = onPacket
            self.isOpen = true
            openError = self.openLocked(dashIPv4: dashIPv4, txPort: txPort, rxPort: rxPort)
        }

        if let openError {
            throw openError
        }
    }

    private func openLocked(dashIPv4: String, txPort: UInt16, rxPort: UInt16) -> Error? {
        closeSocketOnlyLocked()

        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else {
            return K1GHandshakeError.socketBindFailed(errno)
        }

        var yes: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        // Pin control socket to Wi-Fi (en0) so iOS never routes 192.168.1.1 over Cellular (pdp_ip0).
        var ifIndex = if_nametoindex("en0")
        if ifIndex > 0 {
            _ = setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
        }
        MargSanitizedLogger.info("[UDP] Control :\(rxPort)->:\(txPort) bound=\(ifIndex > 0 ? "en0(\(ifIndex))" : "UNBOUND")")

        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = rxPort.bigEndian
        local.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sock, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(sock)
            return K1GHandshakeError.socketBindFailed(err)
        }

        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = txPort.bigEndian
        _ = dashIPv4.withCString { inet_pton(AF_INET, $0, &dest.sin_addr) }

        self.fd = sock
        self.destAddr = dest
        self.expectedSourceIP = dest.sin_addr.s_addr

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: ioQueue)
        let capturedFD = sock
        source.setEventHandler { [weak self] in
            self?.drainReadableLocked()
        }
        source.setCancelHandler {
            Darwin.close(capturedFD)
        }
        self.readSource = source
        source.resume()
        return nil
    }

    public func send(_ data: Data) {
        ioQueue.async { [weak self] in
            guard let self, self.isOpen else { return }
            if self.fd < 0 {
                _ = self.openLocked(dashIPv4: self.lastDashIPv4, txPort: self.lastTxPort, rxPort: self.lastRxPort)
            }
            guard self.fd >= 0 else { return }
            let sent = self.sendLocked(data)
            if sent < 0 {
                let err = errno
                // iOS can reclaim POSIX UDP FDs across screen-lock / background transitions; transparently rebind & retry.
                if err == EBADF || err == EPIPE || err == ENOTCONN || err == ENETRESET {
                    if self.openLocked(dashIPv4: self.lastDashIPv4, txPort: self.lastTxPort, rxPort: self.lastRxPort) == nil {
                        _ = self.sendLocked(data)
                    }
                }
            }
        }
    }

    private func sendLocked(_ data: Data) -> ssize_t {
        guard fd >= 0 else { return -1 }
        var dest = destAddr
        let destLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        return data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return withUnsafePointer(to: &dest) { destPtr in
                destPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.sendto(self.fd, base, data.count, 0, saPtr, destLen)
                }
            }
        }
    }

    public func close() {
        ioQueue.sync {
            closeLocked()
        }
    }

    private func closeLocked() {
        isOpen = false
        packetHandler = nil
        closeSocketOnlyLocked()
    }

    private func closeSocketOnlyLocked() {
        if let source = readSource {
            readSource = nil
            fd = -1
            source.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func drainReadableLocked() {
        guard fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 2048)

        while true {
            var fromAddr = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &fromAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &fromLen)
                }
            }
            if n <= 0 { break }
            guard fromAddr.sin_addr.s_addr == expectedSourceIP else { continue }
            packetHandler?(Data(buffer[0..<n]))
        }
    }
}
