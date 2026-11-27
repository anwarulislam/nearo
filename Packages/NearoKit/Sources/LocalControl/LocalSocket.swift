import Darwin
import Foundation

private func socketError(_ operation: String) -> ControlError {
    ControlError("\(operation) failed (\(String(cString: strerror(errno)))).")
}

private func checkedDirectory(_ endpoint: Endpoint, create: Bool) throws {
    if create && mkdir(endpoint.directory, 0o700) != 0 && errno != EEXIST { throw socketError("Creating control directory") }
    var info = stat()
    guard lstat(endpoint.directory, &info) == 0, info.st_uid == geteuid(),
          info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
        throw ControlError("Private control directory unavailable. Start nearod with the same profile.")
    }
}

private func withAddress<T>(_ endpoint: Endpoint, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let length = socklen_t(MemoryLayout<sockaddr_un>.size)
    address.sun_len = UInt8(length)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: endpoint.path.utf8CString.map { UInt8(bitPattern: $0) }) }
    return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) } }
}

private func configurePeer(_ fd: Int32, timeoutSeconds: Int = 5) throws {
    guard fcntl(fd, F_SETFL, 0) == 0 else { throw socketError("Configuring control socket") }
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw ControlError("Control peer has a different owner.") }
    var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    var enabled: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
}

private let requestLimit = 1024 * 1024
private let replyLimit = 32 * 1024 * 1024

private func readFrame(_ fd: Int32, limit: Int = requestLimit) throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    while data.count < limit {
        let n = read(fd, &buffer, min(buffer.count, limit - data.count))
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw ControlError("Incomplete control message.") }
        let bytes = buffer[..<n]
        if let end = bytes.firstIndex(of: 10) {
            data.append(contentsOf: bytes[..<end])
            return data
        }
        data.append(contentsOf: bytes)
    }
    throw ControlError("Control message is too large.")
}

private func writeFrame<T: Encodable>(_ value: T, _ fd: Int32, limit: Int = requestLimit) throws {
    var data = try JSONEncoder().encode(value)
    data.append(10)
    guard data.count <= limit else { throw ControlError("Control message is too large.") }
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let n = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw socketError("Writing control message") }
            offset += n
        }
    }
}

/// Stream large workspace records on one connection. Every chunk comes from the
/// same immutable reply, even if another client changes the device mid-read.
private func writeReply(_ reply: ControlReply, to fd: Int32) throws {
    let chunkSize = 4 * 1024 * 1024
    guard let content = reply.content, content.count > chunkSize else {
        try writeFrame(reply, fd, limit: replyLimit)
        return
    }
    var start = 0
    while start < content.count {
        let end = min(start + chunkSize, content.count)
        var part = start == 0 ? reply : ControlReply()
        part.content = content.subdata(in: start..<end)
        part.nextOffset = end < content.count ? end : nil
        try writeFrame(part, fd, limit: replyLimit)
        start = end
    }
}

public func submit(_ request: ControlRequest, to endpoint: Endpoint) throws -> ControlReply {
    try checkedDirectory(endpoint, create: false)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw socketError("Creating socket") }
    defer { close(fd) }
    guard withAddress(endpoint, { connect(fd, $0, $1) }) == 0 else {
        throw ControlError("Cannot reach nearod for profile '\(endpoint.name)'.")
    }
    let longRunning = [.listFiles, .photoPreview].contains(request.action) || request.operation?.name == "savePhoto"
    try configurePeer(fd, timeoutSeconds: longRunning ? 120 : 5)
    try writeFrame(request, fd)
    let decoder = JSONDecoder()
    var reply = try decoder.decode(ControlReply.self, from: readFrame(fd, limit: replyLimit))
    while let offset = reply.nextOffset {
        guard offset == reply.content?.count else { throw ControlError("Incomplete workspace reply.") }
        let part = try decoder.decode(ControlReply.self, from: readFrame(fd, limit: replyLimit))
        guard let bytes = part.content, !bytes.isEmpty else { throw ControlError(part.error ?? "Empty workspace chunk.") }
        reply.content?.append(bytes)
        reply.nextOffset = part.nextOffset
    }
    return reply
}

public final class ControlListener: Sendable {
    private let source: DispatchSourceRead
    private let permits = DispatchSemaphore(value: 16)
    private let closed = DispatchGroup()

    public init(endpoint: Endpoint, handler: @escaping @MainActor @Sendable (ControlRequest) async -> ControlReply) throws {
        try checkedDirectory(endpoint, create: true)
        let lockFD = open(endpoint.directory + "/" + endpoint.name + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw socketError("Opening profile lock") }
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            close(lockFD)
            throw ControlError("A service already owns profile '\(endpoint.name)'.")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { close(lockFD); throw socketError("Creating listener") }
        unlink(endpoint.path)
        guard withAddress(endpoint, { bind(fd, $0, $1) }) == 0, chmod(endpoint.path, 0o600) == 0,
              listen(fd, 16) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let error = socketError("Opening control socket")
            close(fd)
            unlink(endpoint.path)
            close(lockFD)
            throw error
        }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        closed.enter()
        source.setCancelHandler { [closed] in
            close(fd)
            unlink(endpoint.path)
            close(lockFD)
            closed.leave()
        }
        source.setEventHandler { [permits] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard permits.wait(timeout: .now()) == .success else { close(client); return }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try configurePeer(client)
                    let request = try JSONDecoder().decode(ControlRequest.self, from: readFrame(client))
                    Task {
                        let result = await handler(request)
                        DispatchQueue.global(qos: .userInitiated).async {
                            do { try writeReply(result, to: client) }
                            catch { try? writeFrame(ControlReply(error: error.localizedDescription), client) }
                            close(client)
                            permits.signal()
                        }
                    }
                } catch {
                    try? writeFrame(ControlReply(error: error.localizedDescription), client)
                    close(client)
                    permits.signal()
                }
            }
        }
        source.resume()
    }

    /// Shutdown is complete once the owner releases the lock after removing its socket.
    public static func hasOwner(_ endpoint: Endpoint) throws -> Bool {
        try checkedDirectory(endpoint, create: false)
        let fd = open(endpoint.directory + "/" + endpoint.name + ".lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return false }
            throw socketError("Checking profile lock")
        }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw socketError("Checking profile owner") }
        return true
    }

    public func stop() {
        source.cancel()
        closed.wait()
    }
    deinit { source.cancel() }
}

/// A live registration distinguishes a thin native client from an older Nearo that owns its own transports.
public final class DesktopClientRegistration {
    private let fd: Int32
    private let path: String

    public init(endpoint: Endpoint) throws {
        try checkedDirectory(endpoint, create: true)
        path = endpoint.directory + "/client-" + String(getpid())
        fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw socketError("Registering the desktop client") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw socketError("Locking the desktop client registration")
        }
    }

    public static func isRegistered(pid: pid_t, endpoint: Endpoint) -> Bool {
        guard (try? checkedDirectory(endpoint, create: false)) != nil else { return false }
        let fd = open(endpoint.directory + "/client-" + String(pid), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    deinit { unlink(path); close(fd) }
}
