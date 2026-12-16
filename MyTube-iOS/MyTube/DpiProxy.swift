import Foundation
import Darwin

/// Локальный HTTP(CONNECT)-прокси на 127.0.0.1 с обходом DPI (порт DpiProxy.java).
/// Для нового домена все режимы и оба источника DNS пробуются параллельно,
/// побеждает тот, от кого сервер первым ответил. Победитель запоминается.
///  0 OOB     : разрез по имени сайта + 1 байт срочных данных между частями
///  1 DISORD  : первая часть с TTL=1 (пропадает), вторая сразу, первая уйдёт повторно позже
///  2 TLSREC  : две TLS-записи + отдельные TCP-пакеты
///  3 SPLIT   : обычный TCP-разрез
///  4 RAW     : без обхода
/// Профилей ByeDPI (libbyedpi) на iOS нет: они не портированы.
final class DpiProxy {
    static let shared = DpiProxy()

    private static let names = ["OOB", "DISORD", "TLSREC", "SPLIT", "RAW"]
    private static let bestLock = NSLock()
    private static var best: [String: Int] = [:]
    private static let whyLock = NSLock()
    private static var why: [String: String] = [:]

    static func bestSnapshot() -> String {
        bestLock.lock()
        defer { bestLock.unlock() }
        return best.map { "\($0.key)=\(names[$0.value / 2])/\($0.value % 2 == 0 ? "doh" : "sys")" }
            .sorted().joined(separator: " ")
    }

    private let stateLock = NSLock()
    private var listenFd: Int32 = -1
    private(set) var port: UInt16 = 0

    private struct First {
        var data = [UInt8]()
        var tls = false
    }

    private final class Result {
        let fd: Int32
        let resp: [UInt8]
        let code: Int
        init(fd: Int32, resp: [UInt8], code: Int) {
            self.fd = fd
            self.resp = resp
            self.code = code
        }
    }

    // MARK: - запуск

    /// Слушает 127.0.0.1. Сначала пробует указанный порт (чтобы после перезапуска порт не менялся), потом любой.
    func start(preferred: UInt16) -> UInt16? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if listenFd >= 0 { return port }
        for want in [preferred, 0] {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            Net.noSigPipe(fd)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = want.bigEndian
            addr.sin_addr.s_addr = 0 // 0.0.0.0: чтобы работал и адрес Wi-Fi телефона; чужих отсекает isLocalPeer
            let rc = withUnsafePointer(to: &addr) { p -> Int32 in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc != 0 || listen(fd, 256) != 0 {
                Darwin.close(fd)
                continue
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            listenFd = fd
            port = UInt16(bigEndian: bound.sin_port)
            Net.spawn("dpi-accept") { [weak self] in self?.acceptLoop(fd) }
            Log.add("прокси слушает порт \(port)")
            return port
        }
        return nil
    }

    func stop() {
        stateLock.lock()
        let fd = listenFd
        listenFd = -1
        stateLock.unlock()
        Net.shut(fd)
    }

    /// Жив ли слушающий сокет (iOS может прибить его, пока приложение было в фоне).
    func isAlive() -> Bool {
        stateLock.lock()
        let p = port
        let ok = listenFd >= 0
        stateLock.unlock()
        guard ok, p != 0, let fd = Net.dial(ip: "127.0.0.1", port: p, timeoutMs: 400) else { return false }
        Net.shut(fd)
        return true
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                break
            }
            if !DpiProxy.isLocalPeer(c) {
                Log.add("чужой клиент отклонён")
                Net.shut(c)
                continue
            }
            Net.noSigPipe(c)
            Net.noDelay(c)
            Net.spawn("dpi-conn") { [weak self] in self?.handle(c) }
        }
        stateLock.lock()
        if listenFd == fd { listenFd = -1 }
        stateLock.unlock()
        Net.shut(fd)
    }

    /// Пускаем только само устройство: адрес клиента равен адресу, на который он пришёл, или это loopback.
    private static func isLocalPeer(_ fd: Int32) -> Bool {
        var peer = sockaddr_in(), me = sockaddr_in()
        var l1 = socklen_t(MemoryLayout<sockaddr_in>.size), l2 = l1
        let a = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &l1) } }
        let b = withUnsafeMutablePointer(to: &me) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &l2) } }
        if a != 0 || b != 0 { return false }
        let p = UInt32(bigEndian: peer.sin_addr.s_addr)
        return p >> 24 == 127 || peer.sin_addr.s_addr == me.sin_addr.s_addr
    }

    // MARK: - обработка соединения

    private func handle(_ c: Int32) {
        var host = "?"
        guard let head = Net.readHead(c) else { Net.shut(c); return }
        let line = head.components(separatedBy: "\r\n").first ?? head
        let p = line.split(separator: " ").map(String.init)
        if p.count < 2 || p[0].uppercased() != "CONNECT" {
            _ = Net.send(c, Array("HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            Net.shut(c)
            return
        }
        let target = p[1]
        var port: UInt16 = 443
        if let idx = target.lastIndex(of: ":") {
            host = String(target[target.startIndex..<idx])
            port = UInt16(target[target.index(after: idx)...]) ?? 443
        } else {
            host = target
        }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }

        let addrs = Dns.resolve(host)
        if addrs.isEmpty {
            Log.countFail()
            Log.add("DNS пусто: \(host)")
            _ = Net.send(c, Array("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            Net.shut(c)
            return
        }
        if host.contains("googlevideo") { Log.add("GV старт \(host) \(addrs.prefix(4))") }
        if !Net.send(c, Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) { Net.shut(c); return }

        var f = First()
        if port == 443 { f = readFirst(c) }

        let remote: Int32
        var firstResp: [UInt8]?
        var modeStr = "-"

        if !f.tls {
            guard let r = Net.dialAny(addrs, port: port) else {
                Log.countFail()
                Log.add("нет соединения \(host):\(port)")
                Net.shut(c)
                return
            }
            remote = r
            if !f.data.isEmpty && !Net.send(r, f.data) { Net.shut(r); Net.shut(c); return }
        } else {
            let key = DpiProxy.hostKey(host)
            DpiProxy.bestLock.lock()
            let b = DpiProxy.best[key]
            DpiProxy.bestLock.unlock()
            var win: Result?
            if let b = b { win = attempt(host, b, f.data, addrs, 3500) }
            if win == nil { win = race(host, f.data, addrs, skip: b) }
            guard let w = win else {
                Log.countFail()
                Log.add("ПРОВАЛ \(host) doh=\(addrs.prefix(4)) sys=\(Dns.system(host).prefix(4))")
                Log.add("причины: \(DpiProxy.whyDump(host))")
                Net.shut(c)
                return
            }
            let nm = DpiProxy.names[w.code / 2] + (w.code % 2 == 0 ? "/doh" : "/sys")
            modeStr = nm
            if b != w.code {
                DpiProxy.bestLock.lock()
                DpiProxy.best[key] = w.code
                DpiProxy.bestLock.unlock()
                Log.add("\(key): \(nm) \(addrs.prefix(4))")
            }
            remote = w.fd
            firstResp = w.resp
        }

        Log.countOK()
        if let fr = firstResp, !Net.send(c, fr) { Net.shut(remote); Net.shut(c); return }

        let pair = Pair(c, remote)
        let t0 = Date()
        let hostF = host
        let modeF = modeStr
        let initial = firstResp?.count ?? 0
        Net.spawn("dpi-down") {
            let down = DpiProxy.pipe(from: remote, to: c, pair: pair)
            if hostF.contains("googlevideo") {
                let sec = Int(Date().timeIntervalSince(t0))
                Log.add("GV \(hostF.prefix(14)) \(modeF) вниз=\((down + initial) / 1024)КБ за \(sec)с")
            }
        }
        _ = DpiProxy.pipe(from: c, to: remote, pair: pair)
    }

    /// Закрывает оба сокета, когда обе стороны закончили.
    private final class Pair {
        let a: Int32, b: Int32
        private var remaining = 2
        private let lock = NSLock()
        init(_ a: Int32, _ b: Int32) { self.a = a; self.b = b }
        func finishOne() {
            shutdown(a, SHUT_RDWR)
            shutdown(b, SHUT_RDWR)
            lock.lock()
            remaining -= 1
            let last = remaining == 0
            lock.unlock()
            if last {
                Net.shut(a)
                Net.shut(b)
            }
        }
    }

    @discardableResult
    private static func pipe(from src: Int32, to dst: Int32, pair: Pair) -> Int {
        var buf = [UInt8](repeating: 0, count: 32768)
        var total = 0
        while true {
            let n = Net.read(src, &buf, timeoutMs: -1)
            if n <= 0 { break }
            if !Net.send(dst, buf, from: 0, count: n) { break }
            total += n
        }
        pair.finishOne()
        return total
    }

    /// Читает первую TLS-запись клиента целиком.
    private func readFirst(_ fd: Int32) -> First {
        var f = First()
        let hdr = Net.readN(fd, 5, timeoutMs: 10000)
        if hdr.count < 5 { f.data = hdr; return f }
        if hdr[0] != 0x16 { f.data = hdr; return f }
        let len = (Int(hdr[3]) << 8) | Int(hdr[4])
        let pl = Net.readN(fd, len, timeoutMs: 10000)
        f.data = hdr + pl
        f.tls = (pl.count == len && len >= 4)
        return f
    }

    // MARK: - попытки и гонка

    private static func note(_ host: String, _ code: Int, _ s: String) {
        whyLock.lock()
        why["\(host)#\(code)"] = s
        whyLock.unlock()
    }

    private static func whyDump(_ host: String) -> String {
        whyLock.lock()
        defer { whyLock.unlock() }
        return (0..<10).map { "\($0)=\(why["\(host)#\($0)"] ?? "-")" }.joined(separator: " ")
    }

    /// Одна попытка. code: st = code / 2 (режим), src = code % 2 (0 DoH, 1 системный DNS).
    private func attempt(_ host: String, _ code: Int, _ hello: [UInt8], _ doh: [String], _ timeoutMs: Int32) -> Result? {
        let st = code / 2, src = code % 2
        var addrs = doh
        if src == 1 {
            addrs = Dns.system(host)
            if addrs.isEmpty || Set(addrs) == Set(doh) { return nil }
        }
        guard let fd = Net.dialAny(addrs, port: 443) else {
            DpiProxy.note(host, code, "connect")
            return nil
        }
        if !DpiProxy.sendHello(fd, hello, st) {
            DpiProxy.note(host, code, "send")
            Net.shut(fd)
            return nil
        }
        var buf = [UInt8](repeating: 0, count: 16384)
        let n = Net.read(fd, &buf, timeoutMs: timeoutMs)
        if n > 0 && buf[0] == 0x16 && DpiProxy.helloMatches(hello, buf, n) {
            return Result(fd: fd, resp: Array(buf[0..<n]), code: code)
        }
        DpiProxy.note(host, code, n == -2 ? "timeout" : (n <= 0 ? "eof" : (buf[0] == 0x16 ? "sid-mismatch" : "b\(buf[0])")))
        Net.shut(fd)
        return nil
    }

    /// Параллельно пробует все режимы и оба источника DNS, возвращает первого ответившего.
    private func race(_ host: String, _ hello: [UInt8], _ doh: [String], skip: Int?) -> Result? {
        let total = 10
        let lock = NSLock()
        let sem = DispatchSemaphore(value: 0)
        var done = false
        var finished = 0
        var winner: Result?

        for code in 0..<total {
            if code == skip {
                lock.lock(); finished += 1; lock.unlock()
                continue
            }
            let to: Int32 = (code / 2 == 4) ? 7000 : 4000
            let dl = DpiProxy.raceDelay(host, code)
            Net.spawn("dpi-race") { [self] in
                if dl > 0 { Net.nap(dl) }
                lock.lock(); let skipIt = done; lock.unlock()
                let r = skipIt ? nil : attempt(host, code, hello, doh, to)
                lock.lock()
                if let r = r {
                    if !done {
                        done = true
                        winner = r
                    } else {
                        Net.shut(r.fd)
                    }
                }
                finished += 1
                lock.unlock()
                sem.signal()
            }
        }

        let deadline = Date().addingTimeInterval(12)
        while true {
            lock.lock()
            let w = winner
            let all = finished >= total
            lock.unlock()
            if let w = w { return w }
            if all { return nil }
            let left = deadline.timeIntervalSinceNow
            if left <= 0 || sem.wait(timeout: .now() + left) == .timedOut {
                lock.lock()
                done = true
                let late = winner
                lock.unlock()
                return late
            }
        }
    }

    // MARK: - вспомогательное

    private static func hostKey(_ host: String) -> String {
        if Dns.isIPv4(host) { return host }
        let p = host.split(separator: ".")
        if p.count <= 2 { return host }
        return String(p[p.count - 2]) + "." + String(p[p.count - 1])
    }

    private static func protectedHost(_ host: String) -> Bool {
        let k = hostKey(host)
        return k == "googlevideo.com" || k == "youtube.com" || k == "ytimg.com" || k == "ggpht.com" || k == "youtu.be"
    }

    /// Сильные режимы стартуют сразу, слабые и «без обхода» позже, иначе при замедлении выигрывает «без обхода».
    private static func raceDelay(_ host: String, _ code: Int) -> Int {
        switch code / 2 {
        case 0, 1: return 0
        case 2: return 150
        case 3: return 250
        default: return protectedHost(host) ? 1500 : 600
        }
    }

    /// Сервер обязан повторить session id из нашего ClientHello. Если не совпал, это ответ на чужой (фейковый) пакет.
    private static func helloMatches(_ hello: [UInt8], _ resp: [UInt8], _ n: Int) -> Bool {
        if n < 44 || hello.count < 44 { return true }
        if resp[5] != 2 { return false }
        let cl = Int(hello[43]), sl = Int(resp[43])
        if cl == 0 || cl != sl || n < 44 + sl { return true }
        for i in 0..<cl where hello[44 + i] != resp[44 + i] { return false }
        return true
    }

    /// Отправляет ClientHello (5 байт заголовка + тело) выбранным способом.
    private static func sendHello(_ fd: Int32, _ hello: [UInt8], _ st: Int) -> Bool {
        let len = hello.count - 5
        if len <= 0 { return Net.send(fd, hello) }
        let pl = Array(hello[5...])
        var cut = findSniCut(pl)
        if cut <= 1 || cut >= len { cut = max(2, len / 2) }

        switch st {
        case 0: // OOB
            if !Net.send(fd, hello, from: 0, count: 5 + cut) { return false }
            if !Net.sendOOB(fd, 0x61) { return false }
            Net.nap(3)
            return Net.send(fd, hello, from: 5 + cut, count: len - cut)
        case 1: // DISORDER
            if !Net.setTtl(fd, 1) { return false }
            if !Net.send(fd, hello, from: 0, count: 5 + cut) { return false }
            Net.nap(30)
            Net.setTtl(fd, 64)
            return Net.send(fd, hello, from: 5 + cut, count: len - cut)
        case 2: // две TLS-записи
            if !writeRec(fd, hello, pl, 0, cut) { return false }
            Net.nap(3)
            return writeRec(fd, hello, pl, cut, len)
        case 3: // TCP-разрез
            if !Net.send(fd, hello, from: 0, count: 5 + cut) { return false }
            Net.nap(3)
            return Net.send(fd, hello, from: 5 + cut, count: len - cut)
        default: // без обхода
            return Net.send(fd, hello)
        }
    }

    private static func writeRec(_ fd: Int32, _ hdr: [UInt8], _ pl: [UInt8], _ from: Int, _ to: Int) -> Bool {
        if to <= from { return true }
        let l = to - from
        var rec = [UInt8]()
        rec.reserveCapacity(5 + l)
        rec.append(hdr[0]); rec.append(hdr[1]); rec.append(hdr[2])
        rec.append(UInt8((l >> 8) & 0xff)); rec.append(UInt8(l & 0xff))
        rec.append(contentsOf: pl[from..<to])
        return Net.send(fd, rec)
    }

    /// Позиция внутри имени сайта (SNI), где резать, или -1.
    private static func findSniCut(_ b: [UInt8]) -> Int {
        func u8(_ i: Int) -> Int? { i >= 0 && i < b.count ? Int(b[i]) : nil }
        func u16(_ i: Int) -> Int? {
            guard let x = u8(i), let y = u8(i + 1) else { return nil }
            return (x << 8) | y
        }
        guard u8(0) == 1 else { return -1 }
        var i = 4 + 2 + 32
        guard let sid = u8(i) else { return -1 }
        i += 1 + sid
        guard let cs = u16(i) else { return -1 }
        i += 2 + cs
        guard let cm = u8(i) else { return -1 }
        i += 1 + cm
        guard let el = u16(i) else { return -1 }
        let extEnd = i + 2 + el
        i += 2
        while i + 4 <= extEnd {
            guard let type = u16(i), let l = u16(i + 2) else { return -1 }
            if type == 0 {
                guard let nameLen = u16(i + 7) else { return -1 }
                return i + 9 + max(1, nameLen / 2)
            }
            i += 4 + l
        }
        return -1
    }
}
