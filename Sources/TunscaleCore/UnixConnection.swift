import Foundation

final class UnixConnection {
    private var fd: Int32

    init(path: String, readTimeout: Int?) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SetupError.failed(String(cString: strerror(errno))) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if let readTimeout {
            var tv = timeval(tv_sec: readTimeout, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            throw SetupError.failed("socket path is too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            let why = String(cString: strerror(errno))
            Darwin.close(fd)
            throw SetupError.failed(why)
        }
    }

    func peerUID() -> uid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    func write(_ data: Data) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, data.count - sent) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw SetupError.failed(String(cString: strerror(errno))) }
            sent += n
        }
    }

    /// Returns nil at end of stream.
    func read() throws -> Data? {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 { return Data(buf[0..<n]) }
            if n == 0 { return nil }
            if errno == EINTR { continue }
            throw SetupError.failed(errno == EAGAIN ? "timed out" : String(cString: strerror(errno)))
        }
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}
