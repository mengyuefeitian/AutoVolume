import Foundation
import Darwin

public enum NTFSQuitCommand: String, Codable, Equatable, Sendable {
    case prepare
    case cancel
}

public struct NTFSQuitChannelRequest: Codable, Equatable, Sendable {
    public var command: NTFSQuitCommand
    public var reason: NTFSQuitReason

    public init(command: NTFSQuitCommand, reason: NTFSQuitReason) {
        self.command = command
        self.reason = reason
    }
}

public enum NTFSQuitChannelError: Error, Equatable {
    case alreadyStarted
    case pathTooLong(String)
    /// Something other than a stale socket owned by this user sits at the socket path.
    case pathOccupied(String)
    /// Another server already answers on the socket path.
    case serverRunning(String)
    case systemCall(String, Int32)
}

/// App -> Agent request/response channel over a local Unix-domain socket.
///
/// Wire format: one JSON request plus `\n`, then one JSON `NTFSQuitOutcome` plus `\n`,
/// one exchange per connection. Both ends reject a peer whose uid is not ours.
public enum NTFSQuitChannel {
    /// `sun_path` holds 104 bytes including the terminating NUL.
    static let maxPathBytes = 103

    /// ~/Library/Application Support/AutoVolume/agent-quit.sock, or
    /// /tmp/com.autovolume.agent-quit.<uid>.sock when that would exceed 103 UTF-8 bytes.
    public static var defaultSocketPath: String {
        let preferred = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AutoVolume", isDirectory: true)
            .appendingPathComponent("agent-quit.sock")
            .path
        if preferred.utf8.count <= maxPathBytes { return preferred }
        return "/tmp/com.autovolume.agent-quit.\(getuid()).sock"
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        return data
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data.last == 0x0A ? data.dropLast() : data)
    }
}

/// Serves quit requests on a background thread, one connection at a time.
///
/// The handler runs on that thread and may block for a long time; only reading the
/// request line is timed out. `stop()` never waits for the handler: it removes the socket
/// file and wakes the accept loop, and the thread closes its descriptors and exits once
/// any running handler returns (its reply then goes to a client that may have given up).
public final class NTFSQuitChannelServer: @unchecked Sendable {
    private enum State {
        case idle
        case running(wakeWrite: Int32, device: dev_t, inode: ino_t)
        case stopped
    }

    private let path: String
    /// How long an accepted connection may take to send its request line.
    private let requestTimeout: TimeInterval
    private let handler: (NTFSQuitChannelRequest) -> NTFSQuitOutcome
    private let lock = NSLock()
    private var state = State.idle

    public init(path: String, requestTimeout: TimeInterval = 5,
                handler: @escaping (NTFSQuitChannelRequest) -> NTFSQuitOutcome) {
        self.path = path
        self.requestTimeout = requestTimeout
        self.handler = handler
    }

    deinit { stop() }

    /// Removes a stale socket of ours, binds, restricts the file to 0600, listens and starts accepting.
    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard case .idle = state else { throw NTFSQuitChannelError.alreadyStarted }
        guard var address = NTFSQuitChannelSocket.address(for: path) else {
            throw NTFSQuitChannelError.pathTooLong(path)
        }
        try createParentDirectoryIfMissing()
        try NTFSQuitChannelSocket.removeStaleSocket(at: path)

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw NTFSQuitChannelError.systemCall("socket", errno) }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        // Accepted sockets inherit this. A queued client that already left makes a later
        // per-socket setsockopt fail with EINVAL, so this is what keeps writes from raising SIGPIPE.
        guard NTFSQuitChannelSocket.disableSigPipe(listener) else {
            let code = errno
            close(listener)
            throw NTFSQuitChannelError.systemCall("setsockopt", code)
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(listener)
            throw NTFSQuitChannelError.systemCall("bind", code)
        }
        var info = stat()
        guard chmod(path, 0o600) == 0, lstat(path, &info) == 0, listen(listener, 8) == 0 else {
            let code = errno
            close(listener)
            unlink(path)
            throw NTFSQuitChannelError.systemCall("chmod/listen", code)
        }
        var wake: [Int32] = [-1, -1]
        guard pipe(&wake) == 0 else {
            let code = errno
            close(listener)
            unlink(path)
            throw NTFSQuitChannelError.systemCall("pipe", code)
        }
        _ = fcntl(wake[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wake[1], F_SETFD, FD_CLOEXEC)

        let handler = self.handler
        let requestTimeout = self.requestTimeout
        let wakeRead = wake[0]
        // The thread owns `listener` and `wakeRead`; `stop()` owns only the write end.
        let thread = Thread {
            Self.acceptLoop(listener: listener, wakeRead: wakeRead,
                            requestTimeout: requestTimeout, handler: handler)
            close(listener)
            close(wakeRead)
        }
        thread.name = "com.autovolume.agent-quit-channel"
        state = .running(wakeWrite: wake[1], device: info.st_dev, inode: info.st_ino)
        thread.start()
    }

    /// Idempotent and non-blocking: unlinks our socket file and closes the wake pipe's write end,
    /// whose EOF ends the accept loop. A running handler is not waited for (see the class comment).
    public func stop() {
        lock.lock()
        guard case let .running(wakeWrite, device, inode) = state else {
            lock.unlock()
            return
        }
        state = .stopped
        lock.unlock()

        var info = stat()
        if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK,
           info.st_dev == device, info.st_ino == inode {
            unlink(path)
        }
        close(wakeWrite)
    }

    private func createParentDirectoryIfMissing() throws {
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, !FileManager.default.fileExists(atPath: parent) else { return }
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            let code = underlying?.domain == NSPOSIXErrorDomain ? Int32(underlying!.code) : EIO
            throw NTFSQuitChannelError.systemCall("mkdir", code)
        }
    }

    private static func acceptLoop(listener: Int32, wakeRead: Int32, requestTimeout: TimeInterval,
                                   handler: (NTFSQuitChannelRequest) -> NTFSQuitOutcome) {
        while true {
            var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&fds, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if fds[1].revents != 0 { return }
            if fds[0].revents & Int16(POLLERR | POLLNVAL) != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else {
                // Transient (EINTR, ECONNABORTED) or resource exhaustion; back off briefly.
                if errno != EINTR && errno != ECONNABORTED { usleep(100_000) }
                continue
            }
            serve(client: client, requestTimeout: requestTimeout, handler: handler)
        }
    }

    private static func serve(client: Int32, requestTimeout: TimeInterval,
                              handler: (NTFSQuitChannelRequest) -> NTFSQuitOutcome) {
        defer { close(client) }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        // Fails (EINVAL) when the peer has already closed: a client that queued and gave up.
        // Its request must not run the handler.
        guard NTFSQuitChannelSocket.disableSigPipe(client),
              NTFSQuitChannelSocket.peerUID(of: client) == getuid() else { return }
        NTFSQuitChannelSocket.setTimeouts(client, seconds: requestTimeout)
        guard let line = NTFSQuitChannelSocket.readLine(from: client,
                                                         deadline: Date().addingTimeInterval(requestTimeout)),
              let request = try? NTFSQuitChannel.decode(NTFSQuitChannelRequest.self, from: line) else { return }
        let outcome = handler(request)
        guard let reply = try? NTFSQuitChannel.encode(outcome) else { return }
        _ = NTFSQuitChannelSocket.writeAll(reply, to: client)
    }
}

public enum NTFSQuitChannelClient {
    /// nil = no confirmed answer (no server, connection refused, timeout, peer uid differs, decode failure).
    /// Returns within about `timeout`; a missing or dead server returns immediately.
    public static func send(_ request: NTFSQuitChannelRequest, path: String,
                            timeout: TimeInterval) -> NTFSQuitOutcome? {
        let deadline = Date().addingTimeInterval(timeout)
        guard var address = NTFSQuitChannelSocket.address(for: path),
              let payload = try? NTFSQuitChannel.encode(request) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        NTFSQuitChannelSocket.disableSigPipe(fd)
        NTFSQuitChannelSocket.setTimeouts(fd, seconds: timeout)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0,
              NTFSQuitChannelSocket.peerUID(of: fd) == getuid(),
              NTFSQuitChannelSocket.writeAll(payload, to: fd),
              let reply = NTFSQuitChannelSocket.readLine(from: fd, deadline: deadline) else { return nil }
        return try? NTFSQuitChannel.decode(NTFSQuitOutcome.self, from: reply)
    }
}

/// Socket plumbing shared by the quit channel's server and client.
enum NTFSQuitChannelSocket {
    /// Upper bound on one request or reply line, as in `NTFSHelperClient.maxReplyBytes`.
    static let maxLineBytes = 1_048_576

    static func address(for path: String) -> sockaddr_un? {
        let bytes = Array(path.utf8CString)
        var address = sockaddr_un()
        guard !path.isEmpty, bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let target = raw.bindMemory(to: CChar.self)
            for index in bytes.indices { target[index] = bytes[index] }
        }
        return address
    }

    /// Removes `path` only if it is a socket owned by this user; never follows symlinks.
    /// Throws if anything else is there.
    static func removeStaleSocket(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw NTFSQuitChannelError.systemCall("lstat", errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == getuid() else {
            throw NTFSQuitChannelError.pathOccupied(path)
        }
        guard !acceptsConnections(at: path) else { throw NTFSQuitChannelError.serverRunning(path) }
        guard unlink(path) == 0 || errno == ENOENT else {
            throw NTFSQuitChannelError.systemCall("unlink", errno)
        }
    }

    /// True if something is listening at `path`. A stale socket refuses the connect at once.
    static func acceptsConnections(at path: String) -> Bool {
        guard var address = address(for: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    static func peerUID(of fd: Int32) -> uid_t? {
        var credential = xucred()
        var size = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &credential, &size) == 0,
              credential.cr_version == XUCRED_VERSION else { return nil }
        return credential.cr_uid
    }

    @discardableResult
    static func disableSigPipe(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// Upper bound for socket timeouts; also keeps `Int(_:)` from trapping on huge or infinite values.
    static let maxTimeoutSeconds: TimeInterval = 3600

    static func setTimeouts(_ fd: Int32, seconds: TimeInterval) {
        // min/max pass NaN through, and Int(NaN) traps; fall back to the upper bound.
        let finiteSeconds = seconds.isFinite ? seconds : maxTimeoutSeconds
        let clamped = min(max(finiteSeconds, 0.001), maxTimeoutSeconds)
        let whole = Int(clamped)
        var tv = timeval(tv_sec: whole, tv_usec: Int32((clamped - Double(whole)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, base + offset, buffer.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    /// Reads until a newline or EOF, giving up at `deadline` (unlike `NTFSHelperClient.readReplyLine`,
    /// whose timeout is per read, so a trickling peer cannot stretch the wait).
    /// Returns nil on timeout, read error, an empty reply or more than `maxLineBytes`.
    static func readLine(from fd: Int32, deadline: Date) -> Data? {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up)))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count < 0 { return nil }
            if count == 0 { break }
            line.append(contentsOf: buffer[0..<count])
            guard line.count <= maxLineBytes else { return nil }
            if buffer[0..<count].contains(0x0A) { break }
        }
        return line.isEmpty ? nil : line
    }
}
