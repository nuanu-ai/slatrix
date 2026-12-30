import Darwin
import Foundation

/// What is left to do once an answer has reached whoever asked. What nobody was there to hear comes again.
@MainActor final class AgentDelivery {
    var confirm: (@MainActor () throws -> Void)?
    nonisolated init() {}
}

/// One command and one reply per connection. The client half-closes after its JSON document.
final class AgentSocket {
    private let url: URL
    private var source: DispatchSourceRead?
    private var lease: Int32 = -1
    private static let unavailable = MatrixServiceError.request("Open Slatrix to use the CLI.")
    private static let invalid = MatrixServiceError.request("Invalid or incomplete CLI response.")
    private static let requestLimit = 256 * 1024
    private static let responseLimit = 8 * 1024 * 1024

    private enum Reply: Codable {
        case result(String)
        case failure(String)
    }

    init(url: URL) { self.url = url }
    deinit { stop() }

    func start(handler: @escaping @Sendable ([String], AgentDelivery) async throws -> String) throws {
        guard source == nil else { return }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Self.unavailable }
        defer { if source == nil { close(lock) } }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
            flock(lock, LOCK_EX | LOCK_NB) == 0
        else { throw Self.unavailable }
        // Only a crashed instance can leave a socket behind while we hold the directory lock.
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), unlink(url.path) == 0 else {
                throw Self.unavailable
            }
        }
        let listener = try Self.openSocket(url, using: Darwin.bind)
        guard chmod(url.path, 0o600) == 0, listen(listener, 16) == 0,
            fcntl(listener, F_SETFL, O_NONBLOCK) == 0
        else {
            close(listener)
            unlink(url.path)
            throw Self.unavailable
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "Slatrix.CLI"))
        let workers = DispatchQueue(label: "Slatrix.CLI.requests", attributes: .concurrent)
        // An agent that waits for messages keeps its connection for up to an hour.
        let capacity = DispatchSemaphore(value: 64)
        source.setEventHandler {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            guard capacity.wait(timeout: .now()) == .success else {
                close(fd)
                return
            }
            workers.async {
                let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                guard !source.isCancelled, (try? Self.configure(fd)) != nil,
                    let data = try? Self.read(fd, limit: Self.requestLimit),
                    let args = try? JSONDecoder().decode([String].self, from: data)
                else {
                    try? stream.close()
                    capacity.signal()
                    return
                }
                Task {
                    let delivery = AgentDelivery()
                    let work = Task { try await handler(args, delivery) }
                    // JSON may start with spaces, so each one only tells the client to wait on, and fails once it is
                    // gone. Anything quick should fail after the client's 20 seconds of silence.
                    let pulse =
                        ["wait", "upload", "download", "search", "dm"].contains(args.first)
                        ? Task {
                            while (try? await Task.sleep(for: .seconds(5))) != nil,
                                Darwin.write(stream.fileDescriptor, " ", 1) == 1
                            {}
                            work.cancel()
                        } : nil
                    let reply: Reply
                    do { reply = .result(try await work.value) } catch {
                        reply = .failure(await MatrixService.safeError(error))
                    }
                    pulse?.cancel()
                    await pulse?.value
                    let isDelivered = await withCheckedContinuation { written in
                        workers.async {
                            written.resume(
                                returning: (try? Self.write(reply, to: stream, limit: Self.responseLimit)) != nil)
                        }
                    }
                    // The client reads until the stream closes, so its next command finds this done.
                    if isDelivered { try? await delivery.confirm?() }
                    try? stream.close()
                    capacity.signal()
                }
            }
        }
        source.setCancelHandler { close(listener) }
        self.source = source
        lease = lock
        source.resume()
    }

    func stop() {
        guard let source else { return }
        source.cancel()
        source.setEventHandler(handler: nil)
        self.source = nil
        unlink(url.path)
        close(lease)
        lease = -1
    }

    static func request(_ arguments: [String], url: URL) throws -> String {
        let fd = try openSocket(url, using: Darwin.connect)
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? stream.close() }
        try configure(fd)
        try write(arguments, to: stream, limit: requestLimit)
        shutdown(fd, SHUT_WR)
        let reply: Reply
        do {
            reply = try JSONDecoder().decode(Reply.self, from: read(fd, limit: responseLimit))
        } catch {
            guard ["send", "upload"].contains(arguments.first) else { throw error }
            throw AgentCommand.unknownDelivery
        }
        switch reply {
        case .result(let result): return result
        case .failure(let message): throw MatrixServiceError.request(message)
        }
    }

    private static func openSocket(_ url: URL, using operation: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32)
        throws -> Int32
    {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = url.path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw MatrixServiceError.request("The CLI socket path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let size = socklen_t(MemoryLayout.size(ofValue: address))
        address.sun_len = UInt8(size)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw unavailable }
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation(fd, $0, size) }
        }
        guard result == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            close(fd)
            throw unavailable
        }
        return fd
    }

    private static func configure(_ fd: Int32) throws {
        var uid = uid_t()
        var gid = gid_t()
        var yes: Int32 = 1
        var timeout = timeval(tv_sec: 20, tv_usec: 0)
        let size = socklen_t(MemoryLayout.size(ofValue: timeout))
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
            fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0
        else { throw unavailable }
    }

    private static func write(_ value: some Encodable, to stream: FileHandle, limit: Int) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= limit else { throw MatrixServiceError.request("CLI message too large.") }
        try stream.write(contentsOf: data)
    }

    private static func read(_ fd: Int32, limit: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count <= limit {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 && !data.isEmpty { return data }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw invalid }
            data.append(contentsOf: buffer.prefix(count))
        }
        throw invalid
    }
}
