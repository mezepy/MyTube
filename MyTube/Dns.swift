import Foundation
import Darwin

/// Резолв имён через DNS-over-HTTPS (только A-записи), системный DNS как запасной.
enum Dns {
    private static let lock = NSLock()
    private static var cache: [String: (Date, [String])] = [:]
    private static let doh = [
        "https://1.1.1.1/dns-query?type=A&name=",
        "https://8.8.8.8/resolve?type=A&name=",
        "https://1.0.0.1/dns-query?type=A&name=",
        "https://8.8.4.4/resolve?type=A&name=",
    ]

    /// Свой URLSession без системного прокси, чтобы DoH не ходил через наш же прокси.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 4
        c.timeoutIntervalForResource = 6
        c.connectionProxyDictionary = [:]
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    static func isIPv4(_ s: String) -> Bool {
        var a = in_addr()
        return inet_pton(AF_INET, s, &a) == 1
    }

    static func resolve(_ host: String) -> [String] {
        if isIPv4(host) { return [host] }
        lock.lock()
        if let c = cache[host], c.0 > Date() {
            lock.unlock()
            return c.1
        }
        lock.unlock()
        let enc = host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? host
        for base in doh {
            if let a = dohQuery(base + enc), !a.isEmpty {
                lock.lock()
                cache[host] = (Date().addingTimeInterval(300), a)
                lock.unlock()
                return a
            }
            Log.add("DoH fail \(base.dropFirst(8).prefix(8)) \(host)")
        }
        Log.add("DNS системный: \(host)")
        return system(host)
    }

    /// Системный (провайдерский) DNS, только IPv4.
    static func system(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var out = [String]()
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let cur = p {
            if cur.pointee.ai_family == AF_INET, let sa = cur.pointee.ai_addr {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var addr = sin.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let s = String(cString: buf)
                        if !out.contains(s) { out.append(s) }
                    }
                }
            }
            p = cur.pointee.ai_next
        }
        return out
    }

    private static func dohQuery(_ urlStr: String) -> [String]? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        let sem = DispatchSemaphore(value: 0)
        var result: [String]?
        let task = session.dataTask(with: req) { data, _, _ in
            defer { sem.signal() }
            guard let data = data,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ans = j["Answer"] as? [[String: Any]] else { return }
            var out = [String]()
            for o in ans {
                if (o["type"] as? Int) == 1, let d = o["data"] as? String, isIPv4(d) { out.append(d) }
            }
            result = out
        }
        task.resume()
        if sem.wait(timeout: .now() + 7) == .timedOut {
            task.cancel()
            return nil
        }
        return result
    }
}
