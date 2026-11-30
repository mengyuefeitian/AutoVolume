import Darwin

/// Transfers one owned file descriptor over a connected Unix stream socket.
/// The caller configures socket timeouts; this utility does not change them.
public enum NTFSDescriptorTransfer {
    public enum Error: Swift.Error, Equatable {
        case systemCall(Int32)
        case invalidMessage
    }

    private static let frame: UInt8 = 0xFD
    private static let headerSize = MemoryLayout<cmsghdr>.size
    private static let alignment = MemoryLayout<UInt32>.alignment

    private static func aligned(_ size: Int) -> Int {
        (size + alignment - 1) & ~(alignment - 1)
    }

    /// The sender keeps ownership of `fd`.
    public static func send(fd: Int32, on socket: Int32) throws {
        var marker = frame
        let descriptor = fd
        var control = [UInt32](repeating: 0, count: aligned(headerSize + MemoryLayout<Int32>.size) / MemoryLayout<UInt32>.size)

        try control.withUnsafeMutableBytes { bytes in
            let header = bytes.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
            header.pointee.cmsg_len = socklen_t(headerSize + MemoryLayout<Int32>.size)
            header.pointee.cmsg_level = SOL_SOCKET
            header.pointee.cmsg_type = SCM_RIGHTS
            bytes.baseAddress!.advanced(by: aligned(headerSize)).storeBytes(of: descriptor, as: Int32.self)

            try withUnsafeMutablePointer(to: &marker) { markerPointer in
                var vector = iovec(iov_base: markerPointer, iov_len: 1)
                try withUnsafeMutablePointer(to: &vector) { vectorPointer in
                    var message = msghdr()
                    message.msg_iov = vectorPointer
                    message.msg_iovlen = 1
                    message.msg_control = bytes.baseAddress
                    message.msg_controllen = socklen_t(bytes.count)
                    while true {
                        let written = sendmsg(socket, &message, 0)
                        if written == 1 { return }
                        if written == -1 && errno == EINTR { continue }
                        throw written == -1 ? Error.systemCall(errno) : Error.invalidMessage
                    }
                }
            }
        }
    }

    /// Returns a new descriptor owned by the caller.
    public static func receive(on socket: Int32) throws -> Int32 {
        var marker: UInt8 = 0
        // Room for multiple descriptors so a malformed transfer can be fully cleaned up.
        var control = [UInt32](repeating: 0, count: 1024)
        return try control.withUnsafeMutableBytes { bytes in
            try withUnsafeMutablePointer(to: &marker) { markerPointer in
                var vector = iovec(iov_base: markerPointer, iov_len: 1)
                return try withUnsafeMutablePointer(to: &vector) { vectorPointer in
                    var message = msghdr()
                    message.msg_iov = vectorPointer
                    message.msg_iovlen = 1
                    message.msg_control = bytes.baseAddress
                    var received: Int
                    while true {
                        message.msg_controllen = socklen_t(bytes.count)
                        message.msg_flags = 0
                        received = recvmsg(socket, &message, 0)
                        if received == -1 && errno == EINTR { continue }
                        if received == -1 { throw Error.systemCall(errno) }
                        break
                    }

                    var descriptors: [Int32] = []
                    var accepted = false
                    defer {
                        if !accepted {
                            for descriptor in descriptors { _ = close(descriptor) }
                        }
                    }

                    let used = Int(message.msg_controllen)
                    var offset = 0
                    var validControl = used <= bytes.count
                    while offset + headerSize <= min(used, bytes.count) {
                        let header = bytes.baseAddress!.advanced(by: offset).load(as: cmsghdr.self)
                        let length = Int(header.cmsg_len)
                        if length < aligned(headerSize) || length > used - offset || length > bytes.count - offset {
                            validControl = false
                            break
                        }
                        if header.cmsg_level != SOL_SOCKET || header.cmsg_type != SCM_RIGHTS {
                            validControl = false
                        } else {
                            let payloadSize = length - aligned(headerSize)
                            let data = bytes.baseAddress!.advanced(by: offset + aligned(headerSize))
                            for index in 0..<(payloadSize / MemoryLayout<Int32>.size) {
                                descriptors.append(data.advanced(by: index * MemoryLayout<Int32>.size).load(as: Int32.self))
                            }
                            if payloadSize % MemoryLayout<Int32>.size != 0 { validControl = false }
                        }
                        offset += aligned(length)
                    }
                    guard received == 1, markerPointer.pointee == frame,
                          message.msg_flags & (MSG_CTRUNC | MSG_TRUNC) == 0,
                          validControl, descriptors.count == 1 else {
                        throw Error.invalidMessage
                    }
                    accepted = true
                    return descriptors[0]
                }
            }
        }
    }
}
