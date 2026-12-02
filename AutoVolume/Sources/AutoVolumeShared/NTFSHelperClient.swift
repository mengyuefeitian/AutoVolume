import Foundation
import Darwin

public protocol NTFSHelperClientProtocol {
    func send(_ request: NTFSHelperRequest) -> NTFSHelperResponse
    /// The returned descriptor belongs to the caller and must be closed.
    func prepareLocalMount(_ request: NTFSHelperRequest) -> (NTFSHelperResponse, Int32?)
}

public extension NTFSHelperClientProtocol {
    func prepareLocalMount(_ request: NTFSHelperRequest) -> (NTFSHelperResponse, Int32?) {
        (NTFSHelperResponse(success: false, message: "local NTFS preparation unavailable"), nil)
    }
}

/// Sets a receive/send timeout on `fileDescriptor` so socket I/O cannot block forever.
/// Mirrors `setSocketTimeouts` in `Sources/AutoVolumeNTFSHelper/main.swift`.
private func setSocketTimeouts(_ fileDescriptor: Int32, seconds: Int) {
    var tv = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fileDescriptor, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

public struct NTFSHelperClient: NTFSHelperClientProtocol {
    private let socketPath: String

    public init(socketPath: String = NTFSHelperSocket.path) {
        self.socketPath = socketPath
    }

    /// Reads the JSON reply one byte at a time so a following SCM_RIGHTS frame
    /// cannot be consumed by an ordinary stream read before recvmsg sees it.
    public func prepareLocalMount(_ request: NTFSHelperRequest) -> (NTFSHelperResponse, Int32?) {
        guard [.prepareLocalMount, .prepareInterceptedLocalMount].contains(request.action) else {
            return (NTFSHelperResponse(success: false, message: "invalid local NTFS request"), nil)
        }
        let clientSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard clientSocket >= 0 else {
            return (NTFSHelperResponse(success: false, message: "failed to create socket"), nil)
        }
        defer { close(clientSocket) }
        setSocketTimeouts(clientSocket, seconds: 60)
        var one: Int32 = 1
        setsockopt(clientSocket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            return (NTFSHelperResponse(success: false, message: "NTFS helper socket path too long"), nil)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let target = raw.bindMemory(to: CChar.self)
            for index in pathBytes.indices { target[index] = pathBytes[index] }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(clientSocket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return (NTFSHelperResponse(success: false, message: "could not connect to NTFSPrivilegedHelper (errno \(errno))"), nil)
        }
        guard let encoded = try? NTFSHelperWireFormat.encode(request),
              encoded.withUnsafeBytes({ write(clientSocket, $0.baseAddress, $0.count) }) == encoded.count else {
            return (NTFSHelperResponse(success: false, message: "failed to write local NTFS request"), nil)
        }
        var reply = Data()
        while reply.count < 4096 {
            var byte: UInt8 = 0
            guard read(clientSocket, &byte, 1) == 1 else {
                return (NTFSHelperResponse(success: false, message: "no local NTFS response"), nil)
            }
            reply.append(byte)
            if byte == 0x0A { break }
        }
        guard reply.last == 0x0A,
              let response = try? NTFSHelperWireFormat.decodeResponse(reply) else {
            return (NTFSHelperResponse(success: false, message: "invalid local NTFS response"), nil)
        }
        guard response.success else { return (response, nil) }
        do {
            return (response, try NTFSDescriptorTransfer.receive(on: clientSocket))
        } catch {
            return (NTFSHelperResponse(success: false, message: "NTFS device handoff failed: \(error)"), nil)
        }
    }

    public func send(_ request: NTFSHelperRequest) -> NTFSHelperResponse {
        let clientSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard clientSocket >= 0 else {
            return NTFSHelperResponse(success: false, message: "failed to create socket")
        }
        defer { close(clientSocket) }

        // Bound the whole mount/unmount round trip: the daemon's own 5s timeout only
        // covers its per-message socket I/O, not the subprocess it runs before
        // responding, so the client needs a longer ceiling to avoid hanging forever
        // if the daemon is slow or wedged. 60s (not 30s) because a hibernated-volume
        // mount now costs two ntfs-3g attempts back to back (~11s each observed in the
        // field) plus two `diskutil unmount` calls in between — a tighter ceiling risks
        // the client giving up right as the daemon's retry was about to succeed.
        setSocketTimeouts(clientSocket, seconds: 60)

        // Writing to a socket whose peer has already closed its end raises SIGPIPE,
        // whose default disposition terminates the process. This is a shared library
        // method that may be called from multiple contexts, so it must not mutate
        // global process signal disposition (unlike the daemon's own
        // `signal(SIGPIPE, SIG_IGN)` at process entry) — SO_NOSIGPIPE scopes the
        // protection to this socket only, surfacing the failure as EPIPE instead.
        var one: Int32 = 1
        setsockopt(clientSocket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            let buffer = rawBuffer.bindMemory(to: CChar.self)
            for index in 0..<min(pathBytes.count, buffer.count) {
                buffer[index] = pathBytes[index]
            }
        }

        let addrSize = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(clientSocket, sockaddrPointer, addrSize)
            }
        }
        guard connectResult == 0 else {
            return NTFSHelperResponse(success: false, message: "could not connect to NTFSPrivilegedHelper (errno \(errno))")
        }

        guard let requestData = try? NTFSHelperWireFormat.encode(request) else {
            return NTFSHelperResponse(success: false, message: "failed to encode request")
        }
        let bytesWritten = requestData.withUnsafeBytes { buffer -> Int in
            write(clientSocket, buffer.baseAddress, buffer.count)
        }
        guard bytesWritten == requestData.count else {
            return NTFSHelperResponse(success: false, message: "failed to write request")
        }

        let reply: Data
        switch Self.readReplyLine(from: clientSocket) {
        case .line(let data):
            reply = data
        case .empty:
            return NTFSHelperResponse(success: false, message: "no response from NTFSPrivilegedHelper")
        case .tooLarge:
            return NTFSHelperResponse(success: false, message: "response from NTFSPrivilegedHelper too large")
        }

        guard let response = try? NTFSHelperWireFormat.decodeResponse(reply) else {
            return NTFSHelperResponse(success: false, message: "failed to decode response")
        }
        return response
    }

    /// Upper bound on one reply; a larger one is treated as a failed response.
    static let maxReplyBytes = 1_048_576

    enum ReplyRead: Equatable {
        case line(Data)
        case empty
        case tooLarge
    }

    /// Reads until the trailing newline or the peer closes. A reply can span several
    /// reads (a long `busyProcesses` list does). Only used by `send`, where nothing
    /// follows the reply; `prepareLocalMount` reads byte-wise so the SCM_RIGHTS frame
    /// after its reply is left for `recvmsg`. A read error or timeout ends the read
    /// with whatever arrived, which then fails to decode unless it is a complete reply.
    static func readReplyLine(from socket: Int32) -> ReplyRead {
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let bytesRead = read(socket, &buffer, buffer.count)
            if bytesRead < 0 && errno == EINTR { continue }
            guard bytesRead > 0 else { break }
            reply.append(contentsOf: buffer[0..<bytesRead])
            guard reply.count <= maxReplyBytes else { return .tooLarge }
            if buffer[bytesRead - 1] == 0x0A { break }
        }
        return reply.isEmpty ? .empty : .line(reply)
    }
}
