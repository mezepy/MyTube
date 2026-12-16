import Foundation
import Darwin

/// Тонкая обёртка над BSD-сокетами (только IPv4, блокирующие вызовы с таймаутами через poll).
enum Net {
    static func spawn(_ name: String, _ body: @escaping () -> Void) {
        let t = Thread { body() }
        t.name = name
        t.stackSize = 256 * 1024
        t.start()
    }

    static func nap(_ ms: Int) {
        usleep(UInt32(ms) * 1000)
    }

    static func noSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func noDelay(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    @discardableResult
    static func setTtl(_ fd: Int32, _ ttl: Int32) -> Bool {
        var v = ttl
        return setsockopt(fd, IPPROTO_IP, IP_TTL, &v, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static func shut(_ fd: Int32) {
        if fd >= 0 { Darwin.close(fd) }
    }

    /// Соединение с IPv4-адресом. nil при ошибке или таймауте.
    static func dial(ip: String, port: UInt16, timeoutMs: Int32) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        noSigPipe(fd)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        if inet_pton(AF_INET, ip, &addr.sin_addr) != 1 {
            Darwin.close(fd)
            return nil
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS {
                Darwin.close(fd)
                return nil
            }
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let n = poll(&p, 1, timeoutMs)
            if n <= 0 {
                Darwin.close(fd)
                return nil
            }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 {
                Darwin.close(fd)
                return nil
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        noDelay(fd)
        return fd
    }

    static func dialAny(_ ips: [String], port: UInt16, timeoutMs: Int32 = 5000) -> Int32? {
        for ip in ips {
            if let fd = dial(ip: ip, port: port, timeoutMs: timeoutMs) { return fd }
        }
        return nil
    }

    /// Читает до cap байт. >0 прочитано, 0 конец потока, -1 ошибка, -2 таймаут. timeoutMs < 0: без таймаута.
    static func read(_ fd: Int32, _ buf: inout [UInt8], timeoutMs: Int32) -> Int {
        if timeoutMs >= 0 {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let n = poll(&p, 1, timeoutMs)
            if n == 0 { return -2 }
            if n < 0 { return -1 }
        }
        let cap = buf.count
        while true {
            let r = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, cap, 0) }
            if r < 0 && errno == EINTR { continue }
            return r
        }
    }

    /// Читает ровно n байт (или меньше, если поток закончился / таймаут).
    static func readN(_ fd: Int32, _ n: Int, timeoutMs: Int32) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(n)
        while out.count < n {
            var chunk = [UInt8](repeating: 0, count: min(16384, n - out.count))
            let k = read(fd, &chunk, timeoutMs: timeoutMs)
            if k <= 0 { break }
            out.append(contentsOf: chunk[0..<k])
        }
        return out
    }

    static func send(_ fd: Int32, _ data: [UInt8], from off: Int = 0, count: Int? = nil) -> Bool {
        let total = count ?? (data.count - off)
        if total <= 0 { return true }
        var sent = 0
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < total {
                let n = Darwin.send(fd, base + off + sent, total - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    static func sendOOB(_ fd: Int32, _ byte: UInt8) -> Bool {
        var b = byte
        return Darwin.send(fd, &b, 1, MSG_OOB) == 1
    }

    /// Читает заголовок CONNECT до пустой строки (побайтно, чтобы не съесть ClientHello).
    static func readHead(_ fd: Int32) -> String? {
        var out = [UInt8]()
        var state = 0
        var one = [UInt8](repeating: 0, count: 1)
        while out.count < 8192 {
            let n = read(fd, &one, timeoutMs: 10000)
            if n <= 0 { return nil }
            let b = one[0]
            out.append(b)
            if (state == 0 || state == 2) && b == 13 { state += 1 }
            else if (state == 1 || state == 3) && b == 10 { state += 1 }
            else { state = (b == 13) ? 1 : 0 }
            if state == 4 { return String(decoding: out, as: UTF8.self) }
        }
        return nil
    }
}
