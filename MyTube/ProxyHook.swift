import Foundation
import Network
import WebKit

/// Направляет трафик WKWebView в локальный прокси.
/// WKWebsiteDataStore.proxyConfigurations появился только в iOS 17, а Xcode 14.2 (SDK 16.2) этого API не знает,
/// поэтому всё делается через runtime: dlsym для nw_proxy_config_create_http_connect и KVC для свойства.
/// Не проверено на устройстве (в сборочной среде не было ни Mac, ни iPhone).
enum ProxyHook {
    private typealias CreateFn = @convention(c) (UnsafeRawPointer, UnsafeRawPointer?) -> UnsafeRawPointer?

    @discardableResult
    static func apply(to store: WKWebsiteDataStore, port: UInt16) -> Bool {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 0)) else {
            Log.add("прокси WKWebView: нужна iOS 17, обход выключен")
            return false
        }
        let sel = NSSelectorFromString("setProxyConfigurations:")
        guard store.responds(to: sel) else {
            Log.add("прокси WKWebView: у WKWebsiteDataStore нет proxyConfigurations")
            return false
        }
        // RTLD_DEFAULT
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "nw_proxy_config_create_http_connect") else {
            Log.add("прокси WKWebView: нет nw_proxy_config_create_http_connect")
            return false
        }
        let create = unsafeBitCast(sym, to: CreateFn.self)
        let endpoint = nw_endpoint_create_host("127.0.0.1", String(port))
        let epPtr = UnsafeRawPointer(Unmanaged.passUnretained(endpoint as AnyObject).toOpaque())
        guard let raw = create(epPtr, nil) else {
            Log.add("прокси WKWebView: конфигурация не создана")
            return false
        }
        let cfg = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
        store.setValue([cfg], forKey: "proxyConfigurations")
        Log.add("прокси WKWebView: 127.0.0.1:\(port)")
        return true
    }
}
