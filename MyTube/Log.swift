import Foundation
import CFNetwork

/// Журнал в памяти (показывается кнопкой LOG).
enum Log {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static var ok = 0
    private static var fail = 0
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func add(_ s: String) {
        lock.lock()
        lines.append(fmt.string(from: Date()) + " " + s)
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
        lock.unlock()
    }

    static func countOK() { lock.lock(); ok += 1; lock.unlock() }
    static func countFail() { lock.lock(); fail += 1; lock.unlock() }

    static func dump() -> String {
        lock.lock()
        defer { lock.unlock() }
        var s = "ok=\(ok) fail=\(fail)\nbest: \(DpiProxy.bestSnapshot())\n\n"
        s += lines.suffix(120).joined(separator: "\n")
        return s
    }
}

/// Самопроверка: какой системный прокси виден приложению и работает ли обход сам по себе (мимо WKWebView).
enum Diag {
    static func run(port: UInt16) {
        if let d = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            Log.add("системный прокси: HTTPS=\(d["HTTPSEnable"] ?? 0) \(d["HTTPSProxy"] ?? "-"):\(d["HTTPSPort"] ?? "-") HTTP=\(d["HTTPEnable"] ?? 0) \(d["HTTPProxy"] ?? "-"):\(d["HTTPPort"] ?? "-")")
        }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(port)]
        let session = URLSession(configuration: c)
        guard let url = URL(string: "https://m.youtube.com/") else { return }
        session.dataTask(with: url) { data, resp, err in
            if let r = resp as? HTTPURLResponse {
                Log.add("самотест через прокси: HTTP \(r.statusCode), \(data?.count ?? 0) байт")
            } else {
                Log.add("самотест через прокси: ошибка \(err?.localizedDescription ?? "?")")
            }
        }.resume()
    }
}
