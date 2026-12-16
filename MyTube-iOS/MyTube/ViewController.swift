import UIKit
import WebKit

final class ViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private static let home = URL(string: "https://m.youtube.com/")!
    private static let preferredPort: UInt16 = 28080

    private var web: WKWebView!
    private var proxyOK = false
    private var warned = false
    private var lastFailed = false

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 15 / 255, green: 15 / 255, blue: 15 / 255, alpha: 1)

        // Прокси надо поднять и повесить на data store ДО создания WKWebView.
        let store = WKWebsiteDataStore.default()
        if let port = DpiProxy.shared.start(preferred: ViewController.preferredPort) {
            proxyOK = ProxyHook.apply(to: store, port: port)
            Diag.run(port: port)
        } else {
            Log.add("не удалось запустить локальный прокси")
        }

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsPictureInPictureMediaPlayback = true
        // Чтобы YouTube видел обычный мобильный Safari, а не встроенный WebView.
        cfg.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"

        let us = WKUserScript(source: ViewController.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(us)
        let startScript = WKUserScript(source: ViewController.startScript.replacingOccurrences(of: "__LAUNCH__", with: UUID().uuidString), injectionTime: .atDocumentStart, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(startScript)
        cfg.userContentController.add(self, name: "mtCopy")

        web = WKWebView(frame: .zero, configuration: cfg)
        web.allowsLinkPreview = false
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.isOpaque = false
        web.backgroundColor = view.backgroundColor
        web.scrollView.backgroundColor = view.backgroundColor
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])

        let logBtn = UIButton(type: .system)
        logBtn.setTitle("LOG", for: .normal)
        logBtn.setTitleColor(.white, for: .normal)
        logBtn.titleLabel?.font = .systemFont(ofSize: 11, weight: .semibold)
        logBtn.backgroundColor = UIColor(white: 0, alpha: 0.55)
        logBtn.layer.cornerRadius = 6
        logBtn.translatesAutoresizingMaskIntoConstraints = false
        logBtn.addTarget(self, action: #selector(showLog), for: .touchUpInside)
        view.addSubview(logBtn)
        NSLayoutConstraint.activate([
            logBtn.widthAnchor.constraint(equalToConstant: 44),
            logBtn.heightAnchor.constraint(equalToConstant: 28),
            logBtn.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -6),
            logBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -60),
        ])

        NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        web.load(URLRequest(url: ViewController.home))
        showChannelBanner()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !proxyOK && !warned {
            warned = true
            let port = DpiProxy.shared.port
            let old = !ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 0))
            let msg = old
                ? "На iOS 16 приложение не может само направить трафик в прокси. Включите его вручную:\nНастройки > Wi-Fi > (i) у вашей сети > Настройка прокси > Вручную.\nСервер: 127.0.0.1 (если не поможет, IP телефона в Wi-Fi из того же экрана)\nПорт: \(port)\nАвторизация: выкл.\nДержите MyTube открытым. Когда закончите, верните прокси в «Выкл.», иначе интернет по Wi-Fi перестанет работать. Работает только по Wi-Fi."
                : "Не удалось направить WKWebView в локальный прокси. Подробности в журнале (LOG)."
            let a = UIAlertController(
                title: "Обход выключен",
                message: msg,
                preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default))
            present(a, animated: true)
        }
    }

    @objc private func enteredBackground() {
        web.evaluateJavaScript("window.__mtBg && window.__mtBg()", completionHandler: nil)
    }

    /// iOS могла закрыть слушающий сокет, пока приложение было в фоне.
    @objc private func becameActive() {
        let old = DpiProxy.shared.port
        if lastFailed { lastFailed = false; web.reload() }
        if old == 0 || DpiProxy.shared.isAlive() { return }
        DpiProxy.shared.stop()
        guard let p = DpiProxy.shared.start(preferred: old) else { return }
        if p != old {
            proxyOK = ProxyHook.apply(to: web.configuration.websiteDataStore, port: p)
            web.reload()
        }
    }

    @objc private func showLog() {
        let vc = LogViewController()
        let nav = UINavigationController(rootViewController: vc)
        present(nav, animated: true)
    }

    // MARK: - плашка с каналом (4 секунды после запуска)

    private static let channelURL = URL(string: "https://t.me/mizipy")!

    private func showChannelBanner() {
        let b = UIControl()
        b.backgroundColor = UIColor(red: 0.16, green: 0.62, blue: 0.86, alpha: 1)
        b.layer.cornerRadius = 16
        b.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "paperplane.fill"))
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let label = UILabel()
        label.text = "Наш канал в Telegram"
        label.textColor = .white
        label.font = .systemFont(ofSize: 15, weight: .semibold)

        let st = UIStackView(arrangedSubviews: [icon, label])
        st.axis = .horizontal
        st.spacing = 10
        st.alignment = .center
        st.isUserInteractionEnabled = false
        st.translatesAutoresizingMaskIntoConstraints = false
        b.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: b.topAnchor, constant: 10),
            st.bottomAnchor.constraint(equalTo: b.bottomAnchor, constant: -10),
            st.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: 16),
            st.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: -16),
        ])

        view.addSubview(b)
        NSLayoutConstraint.activate([
            b.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            b.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            b.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
        ])
        b.addTarget(self, action: #selector(channelTapped(_:)), for: .touchUpInside)

        b.alpha = 0
        b.transform = CGAffineTransform(translationX: 0, y: -16)
        UIView.animate(withDuration: 0.3) {
            b.alpha = 1
            b.transform = .identity
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.3) { [weak b] in
            guard let b = b, b.superview != nil else { return }
            UIView.animate(withDuration: 0.3, animations: { b.alpha = 0 }, completion: { _ in b.removeFromSuperview() })
        }
    }

    @objc private func channelTapped(_ sender: UIControl) {
        sender.removeFromSuperview()
        UIApplication.shared.open(ViewController.channelURL)
    }

    // MARK: - WKNavigationDelegate / WKUIDelegate

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        lastFailed = true
        Log.add("WV ошибка \(e.code) \(e.localizedDescription) \(webView.url?.host ?? "")")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        Log.add("WV сбой \(e.code) \(e.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Log.add("WV процесс завершён, перезагрузка")
        webView.reload()
    }

    /// Копирование комментария из Shorts (обычное выделение текста в странице отключено).
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "mtCopy", let t = message.body as? String, !t.isEmpty {
            UIPasteboard.general.string = t
        }
    }

    // MARK: - ссылки: чужие сайты открываем в браузере, YouTube остаётся в приложении

    private static let internalSuffixes = [
        "youtube.com", "youtu.be", "google.com", "gstatic.com", "ytimg.com", "googleusercontent.com",
        "googleapis.com", "ggpht.com", "doubleclick.net", "youtube-nocookie.com",
    ]

    private static func isInternal(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        return internalSuffixes.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// Адрес, который надо открыть во внешнем браузере, или nil, если страница остаётся в приложении.
    private static func externalTarget(for url: URL, userInitiated: Bool) -> URL? {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "blob" || scheme == "data" || scheme == "javascript" { return nil }
        if scheme == "vnd.youtube" || scheme == "youtube" { return URL(string: "about:blank") } // не отдавать в приложение YouTube
        if scheme != "http" && scheme != "https" { return url }
        // Ссылки из описаний идут через youtube.com/redirect?q=<адрес>
        if isInternal(url.host), url.path == "/redirect",
           let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "q" })?.value,
           let target = URL(string: q), target.scheme?.hasPrefix("http") == true {
            return target
        }
        if !isInternal(url.host) && userInitiated { return url }
        return nil
    }

    private func openExternal(_ url: URL) {
        if url.absoluteString == "about:blank" { return }
        Log.add("в браузер: \(url.host ?? url.absoluteString)")
        UIApplication.shared.open(url)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        if !isMain { decisionHandler(.allow); return }
        if let ext = ViewController.externalTarget(for: url, userInitiated: navigationAction.navigationType != .other) {
            openExternal(ext)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// target=_blank: чужое открываем в браузере, своё в том же окне.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            if let ext = ViewController.externalTarget(for: url, userInitiated: true) {
                openExternal(ext)
            } else {
                webView.load(navigationAction.request)
            }
        }
        return nil
    }

    // MARK: - скрипт: автопрокрутка Shorts и скрытие баннеров «открыть в приложении»

    /// Страница не должна узнать, что приложение свёрнуто, иначе YouTube ставит видео на паузу.
    private static let startScript = #"""
    (function(){
      try {
        if (localStorage.getItem('mtLaunch') !== '__LAUNCH__') {
          localStorage.setItem('mtLaunch', '__LAUNCH__');
          localStorage.removeItem('mtAuto');
          localStorage.removeItem('mtBg');
        }
      } catch (e) {}
      function bgOn(){ try { return localStorage.getItem('mtBg') === '1'; } catch (e) { return false; } }
      try {
        Object.defineProperty(document, 'hidden', {configurable: true, get: function(){ return bgOn() ? false : document.__proto__.__lookupGetter__('hidden').call(document); }});
        Object.defineProperty(document, 'webkitHidden', {configurable: true, get: function(){ return false; }});
        Object.defineProperty(document, 'visibilityState', {configurable: true, get: function(){ return bgOn() ? 'visible' : document.__proto__.__lookupGetter__('visibilityState').call(document); }});
      } catch (e) {}
      ['visibilitychange', 'webkitvisibilitychange', 'pagehide', 'freeze'].forEach(function(n){
        window.addEventListener(n, function(e){ if (bgOn()) e.stopImmediatePropagation(); }, true);
        document.addEventListener(n, function(e){ if (bgOn()) e.stopImmediatePropagation(); }, true);
      });
    })();
    """#

    private static let script = #"""
    (function(){
      if (window.__mtShorts) return; window.__mtShorts = 1;

      // --- нельзя выделять и копировать текст ---
      var st = document.createElement('style');
      st.textContent =
        'ytm-open-app-promo-renderer,ytm-mealbar-promo-renderer{display:none!important}' +
        '*{-webkit-user-select:none!important;user-select:none!important;-webkit-touch-callout:none!important}' +
        'input,textarea,[contenteditable],[contenteditable] *{-webkit-user-select:text!important;user-select:text!important}' +
        '.mt-copy{margin:0 8px;padding:4px 10px;border:0;border-radius:12px;background:rgba(255,255,255,.12);color:#fff;font:12px -apple-system,sans-serif}';
      (document.head || document.documentElement).appendChild(st);
      function editable(t){ return t && t.closest && t.closest('input,textarea,[contenteditable]'); }
      ['copy','cut','contextmenu','selectstart','dragstart'].forEach(function(n){
        document.addEventListener(n, function(e){ if (!editable(e.target)) e.preventDefault(); }, true);
      });

      function toast(t){
        var d = document.createElement('div');
        d.textContent = t;
        d.style.cssText = 'position:fixed;left:50%;bottom:90px;transform:translateX(-50%);background:#333;color:#fff;padding:8px 14px;border-radius:16px;font:14px -apple-system,sans-serif;z-index:2147483647';
        document.body.appendChild(d);
        setTimeout(function(){ d.remove(); }, 1200);
      }

      // --- автопрокрутка Shorts (включается долгим нажатием на видео) ---
      function autoOn(){ try { return localStorage.getItem('mtAuto') === '1'; } catch (e) { return false; } }
      function setAuto(on){ try { localStorage.setItem('mtAuto', on ? '1' : '0'); } catch (e) {} toast('Автопрокрутка: ' + (on ? 'вкл' : 'выкл')); }
      function playing(){
        var vs = document.querySelectorAll('video'), i;
        for (i = 0; i < vs.length; i++) if (!vs[i].paused) return vs[i];
        return vs.length ? vs[0] : null;
      }
      function scroller(v){
        var e = v.parentElement;
        while (e && e !== document.body) {
          var cs = getComputedStyle(e);
          if ((cs.overflowY === 'auto' || cs.overflowY === 'scroll') && e.scrollHeight > e.clientHeight + 10) return e;
          e = e.parentElement;
        }
        return document.scrollingElement || document.documentElement;
      }
      function next(v){
        var b = document.querySelector('#navigation-button-down button, button[aria-label*="Next video"], button[aria-label*="Следующ"]');
        if (b) { b.click(); return; }
        var s = scroller(v);
        s.scrollBy({top: (s.clientHeight || window.innerHeight), behavior: 'smooth'});
      }
      var armed = null;
      setInterval(function(){
        if (location.pathname.indexOf('/shorts/') !== 0 || !autoOn()) return;
        var v = playing();
        if (!v || v.paused || !isFinite(v.duration) || v.duration < 1) return;
        if (v.currentTime < 1) { armed = null; return; }
        if (v.currentTime >= v.duration - 0.5 && armed !== location.pathname) {
          armed = location.pathname;
          next(v);
        }
      }, 150);

      // --- пункты в меню «три точки»: скорость до 5x, фон, PiP, автопрокрутка (Shorts) ---
      function pip(v){
        try {
          if (!v) return;
          v.disablePictureInPicture = false;
          if (v.webkitSetPresentationMode) v.webkitSetPresentationMode('picture-in-picture');
          else if (v.requestPictureInPicture) v.requestPictureInPicture();
        } catch (e) {}
      }
      var ICON_AUTO = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACEAAAArCAYAAAD2f+EJAAAACXBIWXMAAAsTAAALEwEAmpwYAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAOdEVYdFNvZnR3YXJlAEZpZ21hnrGWYwAAANFJREFUeAHt11EKgzAQRdGxK3H/m0h3YHfgUqaKfVBLTGZeYujHXPBDg8lBCaIImarO25H0aNnPZWQfwKrn1mGQC8A4SAVwP8QIuA/iBPSHkIB+kEZAO0Tru8B7ffasb9qGF2N9tq91otyg5/5mQAnRBPHeWEJQEEZeQ7jmVfLRWRDm+fX4DKsH4EEYIEkYgBdRg+yDyQtgEAXIggG8kmQBsIgvyGm9Schyi05bQvSQPygQKBAoECgQKBAoECgQKBAoECgQqAXx/Dl/yejY/5Vcb0MR+SAyHAFfAAAAAElFTkSuQmCC';
      var ICON_PIP = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADQAAAAoCAYAAACxbNkLAAAACXBIWXMAAAsTAAALEwEAmpwYAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAOdEVYdFNvZnR3YXJlAEZpZ21hnrGWYwAAATxJREFUeAHtmYttwzAMRKlMkG7gTtB2omSDOBM02aAbtJ0o2SDeoN6APaYqYDPKBxBgkAYfcJAhCwbPkg2RSjSAmZdoNtAaasg2x6x9Sqm7uAszK+iH/SExt9rMhv2zEi8JFw3aA7Qk3/TQs8zOV8Htjv++J5NIbFBbiltuHlRnS07IL37IiQou3Sy9PFMj5Bvi4SD8AhM5Qse/oJkRhqwThqwThqwThqwThqwThmrgujT/xDkrvcWku+1zvlJXfOkR3pN65jj+iQ0xVaLji/TBG2HIOmHIOmGokp7q6O4NmNrQlh4I6gryMvb3Bs2/0OitFKz7xFCn+twU64HefR9LFXyhtTxTuUj/Xoj7M+XAZVs/hwOvtwX+AXKxJf+MD4/zMvN6aLz+96GTpQbNDnqBXsk2HfQNfeRVduYXDF6KGtXLu/UAAAAASUVORK5CYII=';
      var ICON_SPEED = 'data:image/svg+xml;utf8,' + encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><path fill='none' stroke='white' stroke-width='2' stroke-linecap='round' d='M12 3a9 9 0 1 0 9 9'/><path fill='none' stroke='white' stroke-width='2' stroke-linecap='round' d='M12 12l5-5'/></svg>");
      var ICON_BG = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADQAAAAqCAYAAAD8pHgAAAAACXBIWXMAAAsTAAALEwEAmpwYAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAOdEVYdFNvZnR3YXJlAEZpZ21hnrGWYwAAAd1JREFUeAHtmOFxwjAMhRUmgA3SDdoNGKEbkA2aThCYJN2AERgh3SB0AtjgVW7yIzg+ZJuAlR7fnS5HsGO92JFlEQ0AsGbbs7XQR8u2IYGsF7Lky55tTbo5Z1m2utZg0V9r0i/GcJYaLHh2Cr6+k36MmJ3YCt03M6RhW9NcwTgAvNKMyYyCixsMzZgF/TOegrQTJMhswGwVdGQSJhrXbLnt5AVXxGzYTtCH8akMEsS3P6CfvzxPDNvoprRhW5JuTCbxIs4Q3/pyvI0tuoQ2Cei+5dLll4+gxmpSkhL6Fzuk9VlytsgVNxGz3kfQr5LT8F6wIG2pke3fM1OIBa5N8E4DSUHh6v8R41RTChv5Jzks/R85cAuPgkfEc5MJGgrL6QbsB6YOCjmbEVVjqmWYeIbs2aookJF/0CNoKMz7+7I7a92HfigWRTNkzjVbCmTkH3QIqhGZvWsTdMCNRU2XoOGxuhU7TDOwGfNuG2uBLrKYQQqxw+0DbzHh4TDYvwkFHXCH5NT2Tzzb2CKe56EHEywICYsjNi5ffAQdrd9qiiSMHSm/xR4YV1YMJdKXsSqHX7VPUDCOm/1pDoXGN3HJ9SWrT9LPjn09erful5nWYn1BMXDHHF1puEF6Wjiyjl/e2RtgobED+wAAAABJRU5ErkJggg==';

      // скорость
      function rateVal(){ try { var r = parseFloat(localStorage.getItem('mtRate')); return r > 0 ? r : 0; } catch (e) { return 0; } }
      function applyRate(){
        var r = rateVal();
        if (!r) return;
        var vs = document.querySelectorAll('video');
        for (var i = 0; i < vs.length; i++) if (vs[i].playbackRate !== r) { try { vs[i].playbackRate = r; } catch (e) {} }
      }
      function setRate(r){
        try { localStorage.setItem('mtRate', r === 1 ? '' : String(r)); } catch (e) {}
        if (r === 1) { var vs = document.querySelectorAll('video'); for (var i = 0; i < vs.length; i++) vs[i].playbackRate = 1; }
        else applyRate();
        toast('Скорость: ' + r + 'x');
      }
      setInterval(applyRate, 400);
      function speedMenu(){
        if (document.getElementById('mt-menu')) return;
        var d = document.createElement('div');
        d.id = 'mt-menu';
        d.style.cssText = 'position:fixed;left:0;right:0;top:0;bottom:0;z-index:2147483647;background:rgba(0,0,0,.5);display:flex;align-items:flex-end;justify-content:center';
        var box = document.createElement('div');
        box.style.cssText = 'width:100%;max-width:480px;background:#212121;border-radius:16px 16px 0 0;padding:12px 12px calc(12px + env(safe-area-inset-bottom));font:16px -apple-system,sans-serif;color:#fff;display:flex;flex-wrap:wrap;gap:8px';
        var cur = rateVal() || 1;
        [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3, 4, 5].forEach(function(r){
          var b = document.createElement('button');
          b.textContent = (r === 1 ? 'Обычная' : r + 'x');
          b.style.cssText = 'flex:1 1 28%;padding:14px 4px;border:0;border-radius:12px;color:#fff;font:inherit;background:' + (r === cur ? '#3ea6ff' : '#333');
          b.addEventListener('click', function(e){ e.stopPropagation(); setRate(r); d.remove(); });
          box.appendChild(b);
        });
        d.addEventListener('click', function(){ d.remove(); });
        d.appendChild(box);
        document.body.appendChild(d);
      }

      // фоновое воспроизведение
      function bgOn(){ try { return localStorage.getItem('mtBg') === '1'; } catch (e) { return false; } }
      function setBg(on){ try { localStorage.setItem('mtBg', on ? '1' : '0'); } catch (e) {} toast('Фон: ' + (on ? 'вкл' : 'выкл')); }
      var lastPlay = 0;
      setInterval(function(){ var v = playing(); if (v && !v.paused) lastPlay = Date.now(); }, 300);
      window.__mtBg = function(){
        if (!bgOn()) return;
        [300, 1200, 2500].forEach(function(ms){
          setTimeout(function(){
            var v = playing();
            if (v && v.paused && Date.now() - lastPlay < 4000) { try { v.play(); } catch (e) {} }
          }, ms);
        });
      };

      // свайп вниз по плееру обычного видео открывает главную
      (function(){
        var sx = 0, sy = 0, ok = false;
        document.addEventListener('touchstart', function(e){
          ok = false;
          if (location.pathname.indexOf('/watch') !== 0 || e.touches.length !== 1) return;
          if (document.webkitFullscreenElement || document.fullscreenElement) return;
          var v = document.querySelector('video');
          if (!v) return;
          var r = v.getBoundingClientRect(), p = e.touches[0];
          if (p.clientX < r.left || p.clientX > r.right || p.clientY < r.top || p.clientY > r.bottom) return;
          sx = p.clientX; sy = p.clientY; ok = true;
        }, {passive: true});
        document.addEventListener('touchend', function(e){
          if (!ok) return;
          ok = false;
          var p = e.changedTouches[0];
          if (p.clientY - sy > 110 && Math.abs(p.clientX - sx) < 70) location.assign('https://m.youtube.com/');
        }, {passive: true});
      })();

      // плавающие кнопки на странице обычного видео: PiP и фоновый звук
      function floatBar(){
        var bar = document.getElementById('mt-bar');
        if (location.pathname.indexOf('/watch') !== 0) { if (bar) bar.remove(); return; }
        if (bar) { var bb = bar.querySelector('[data-bg]'); if (bb) bb.style.boxShadow = bgOn() ? '0 0 0 2px #3ea6ff inset' : 'none'; return; }
        bar = document.createElement('div');
        bar.id = 'mt-bar';
        bar.style.cssText = 'position:fixed;right:10px;bottom:170px;z-index:2147483000;display:flex;flex-direction:column;gap:10px';
        function mk(icon, fn, isBg){
          var b = document.createElement('button');
          b.style.cssText = 'width:44px;height:44px;border:0;border-radius:22px;background:rgba(0,0,0,.65);display:flex;align-items:center;justify-content:center;padding:0';
          if (isBg) b.setAttribute('data-bg', '1');
          var i = document.createElement('img');
          i.src = icon;
          i.style.cssText = 'width:24px;height:24px;object-fit:contain;pointer-events:none';
          b.appendChild(i);
          b.addEventListener('click', function(e){ e.stopPropagation(); e.preventDefault(); fn(); }, true);
          bar.appendChild(b);
        }
        mk(ICON_PIP, function(){ pip(playing()); }, false);
        mk(ICON_BG, function(){ setBg(!bgOn()); floatBar(); }, true);
        document.body.appendChild(bar);
      }
      setInterval(floatBar, 700);

      function findText(re){
        var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null), n;
        while ((n = w.nextNode())) {
          var s = n.nodeValue;
          if (s && s.length < 40 && re.test(s.trim()) && n.parentElement && n.parentElement.offsetParent !== null) return n;
        }
        return null;
      }
      function rowOf(el){
        while (el && el.parentElement && !el.querySelector('svg')) el = el.parentElement;
        if (!el) return null;
        var h = el.getBoundingClientRect().height;
        while (el.parentElement && el.parentElement !== document.body) {
          var ph = el.parentElement.getBoundingClientRect().height;
          if (ph > h * 1.3 + 4) break;
          if ((el.parentElement.innerText || '').length > (el.innerText || '').length + 3) break;
          el = el.parentElement;
        }
        return el;
      }
      function setLabel(row, label){
        var w = document.createTreeWalker(row, NodeFilter.SHOW_TEXT, null), n, first = true;
        while ((n = w.nextNode())) {
          if (!n.nodeValue.trim()) continue;
          if (first) { n.nodeValue = label; first = false; } else n.nodeValue = '';
        }
      }
      function closeSheet(){
        setTimeout(function(){
          var b = document.elementFromPoint(window.innerWidth / 2, 20);
          if (b) b.click();
        }, 60);
      }
      function makeItem(anchor, icon, label, action){
        var c = anchor.cloneNode(true);
        c.setAttribute('data-mt-item', '1');
        setLabel(c, label);
        var svgs = c.querySelectorAll('svg');
        for (var q = 1; q < svgs.length; q++) svgs[q].remove();
        var svg = svgs[0];
        if (svg) {
          var sp;
          if (icon.indexOf('data:') === 0) {
            sp = document.createElement('img');
            sp.src = icon;
            sp.style.cssText = 'display:inline-block;width:24px;height:24px;object-fit:contain';
          } else {
            sp = document.createElement('span');
            sp.textContent = icon;
            sp.style.cssText = 'display:inline-block;width:24px;text-align:center;font:700 20px/24px -apple-system,sans-serif;color:#fff';
          }
          svg.parentNode.replaceChild(sp, svg);
        }
        c.addEventListener('click', function(e){
          e.stopImmediatePropagation(); e.preventDefault();
          action(c);
        }, true);
        return c;
      }
      function addMenuItems(){
        var isShorts = location.pathname.indexOf('/shorts/') === 0;
        // шестерёнка плеера и меню Shorts содержат строку «Скорость воспроизведения»
        var spd = findText(/^(Скорость воспроизведения|Playback speed)$/);
        var rep = spd ? null : (isShorts ? findText(/^(Пожаловаться|Report)$/) : null);
        var hit = spd || rep;
        if (!hit) return;
        var anchor = rowOf(hit.parentElement);
        if (!anchor || !anchor.parentElement || anchor.parentElement.querySelector('[data-mt-item]')) return;
        if ((anchor.innerText || '').length > 60) return;
        var par = anchor.parentElement;
        function put(el){ par.insertBefore(el, anchor); }
        put(makeItem(anchor, ICON_SPEED, 'Скорость: ' + (rateVal() || 1) + 'x', function(){
          closeSheet();
          setTimeout(speedMenu, 200);
        }));
        put(makeItem(anchor, ICON_BG, 'Фоновое воспроизведение: ' + (bgOn() ? 'вкл' : 'выкл'), function(){
          setBg(!bgOn());
          closeSheet();
        }));
        put(makeItem(anchor, ICON_PIP, 'Картинка в картинке', function(){
          pip(playing());
          closeSheet();
        }));
        if (isShorts) {
          put(makeItem(anchor, ICON_AUTO, 'Автопрокрутка: ' + (autoOn() ? 'вкл' : 'выкл'), function(){
            setAuto(!autoOn());
            closeSheet();
          }));
        }
        var oa = findText(/^(Открыть в приложении|Open in app)$/);
        if (oa) { var r = rowOf(oa.parentElement); if (r && (r.innerText || '').length < 60) r.style.display = 'none'; }
      }
      setInterval(addMenuItems, 500);

      // --- кнопка «Копировать» у комментариев в Shorts ---
      var SEL = 'ytm-comment-thread-renderer,ytm-comment-renderer,ytm-comment-view-model,ytd-comment-view-model,ytd-comment-renderer';
      function likeBtn(c){
        var bs = c.querySelectorAll('button'), i;
        for (i = 0; i < bs.length; i++) {
          var a = (bs[i].getAttribute('aria-label') || '').toLowerCase();
          if (/like|нрав|лайк/.test(a) && !/dislike|не нрав|дизлайк/.test(a)) return bs[i];
        }
        return null;
      }
      function commentText(c){
        var t = c.querySelector('#content-text,.comment-text,.comment-content,ytm-expandable-text,.yt-core-attributed-string,[class*="comment-text"]');
        return ((t || c).innerText || '').trim();
      }
      function addCopy(){
        if (location.pathname.indexOf('/shorts/') !== 0) return;
        var cs = document.querySelectorAll(SEL);
        for (var i = 0; i < cs.length; i++) {
          var c = cs[i];
          if (c.querySelector(SEL) || c.querySelector('.mt-copy')) continue;
          var lb = likeBtn(c);
          if (!lb || !lb.parentNode) continue;
          var b = document.createElement('button');
          b.className = 'mt-copy';
          b.textContent = 'Копировать';
          (function(c){
            b.addEventListener('click', function(e){
              e.stopPropagation(); e.preventDefault();
              var t = commentText(c);
              try { window.webkit.messageHandlers.mtCopy.postMessage(t); } catch (err) {}
              toast('Скопировано');
            }, true);
          })(c);
          lb.parentNode.insertBefore(b, lb.nextSibling);
        }
      }
      setInterval(addCopy, 800);
    })();
    """#
}
