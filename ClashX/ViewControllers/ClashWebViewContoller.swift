//
//  ClashWebViewContoller.swift
//  ClashX
//
//  Created by yicheng on 2018/8/28.
//  Copyright © 2018年 west2online. All rights reserved.
//

import Cocoa
import RxCocoa
import RxSwift
import WebKit

enum WebCacheCleaner {
    @MainActor
    static func clean(dataStore: WKWebsiteDataStore? = nil) async {
        // New bundled assets need a fresh HTTP cache. Dashboard preferences live in
        // website data such as local storage and IndexedDB, which must survive updates.
        let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        await (dataStore ?? .default()).removeData(ofTypes: cacheTypes, modifiedSince: .distantPast)
        Logger.log("[WebCacheCleaner] Dashboard HTTP caches deleted")
    }
}

enum DashboardLaunchURL {
    static func local(port: String, secret: String, dashboard: WebDashboard) -> URL? {
        guard let portNumber = Int(port), (1...65535).contains(portNumber) else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = portNumber
        components.path = "/ui/\(dashboard.resourceDirectoryName)/"
        let parameters = [("hostname", "127.0.0.1"), ("port", port)] +
            (secret.isEmpty ? [] : [("secret", secret)])
        // Escape separators, including '+'; dashboard parsers treat it as a space.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let query = parameters.compactMap { key, value in
            value.addingPercentEncoding(withAllowedCharacters: unreserved).map { "\(key)=\($0)" }
        }.joined(separator: "&")
        switch dashboard {
        case .metacubexd:
            // MetaCubeXD reads the hash router's query, not the HTTP query.
            components.percentEncodedFragment = "/?" + query
        case .zashboard:
            // Enter setup explicitly: a persisted backend can bypass it even
            // when its password no longer matches the local controller.
            components.percentEncodedFragment = "/setup?" + query
        case .yacd:
            components.percentEncodedQuery = query
        }
        return components.url
    }

    static let refreshZashboardCredential = """
    (() => {
      const url = new URL(location.href);
      if (url.protocol !== 'http:' || url.hostname !== '127.0.0.1' ||
          url.pathname !== '/ui/zashboard/' || !url.hash.startsWith('#/setup?')) return;
      const query = new URLSearchParams(url.hash.slice('#/setup?'.length));
      if (query.get('hostname') !== url.hostname || query.get('port') !== (url.port || '80')) return;
      const storageKey = 'setup/api-list';
      try {
        const entries = JSON.parse(localStorage.getItem(storageKey) || '[]');
        if (!Array.isArray(entries)) return;
        const password = query.get('secret') || '';
        let changed = false;
        for (const entry of entries) {
          if (entry?.type !== 'clash' || entry.protocol !== 'http' ||
              entry.host !== url.hostname || String(entry.port) !== (url.port || '80') ||
              entry.secondaryPath) continue;
          if (entry.password !== password) {
            entry.password = password;
            changed = true;
          }
        }
        if (changed) localStorage.setItem(storageKey, JSON.stringify(entries));
      } catch {
        // Setup can still authenticate and add the backend without migration.
      }
    })();
    """

}

class ClashWebViewWindowController: NSWindowController {
    var onWindowClose: (() -> Void)?

    static func create() -> ClashWebViewWindowController {
        let win = NSWindow()
        win.center()
        let wc = ClashWebViewWindowController(window: win)
        wc.contentViewController = ClashWebViewContoller()
        return wc
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(self)
        window?.delegate = self
    }
}

extension ClashWebViewWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        onWindowClose?()
        if let contentVC = contentViewController as? ClashWebViewContoller, let win = window {
            if !win.styleMask.contains(.fullScreen) {
                contentVC.lastSize = win.frame.size
            }
        }
    }
}

class ClashWebViewContoller: NSViewController {
    let webview: CustomWKWebView = .init()
    let disposeBag = DisposeBag()
    let minSize = NSSize(width: 920, height: 580)
    private var loadedDashboardURL: URL?
    var lastSize: CGSize? {
        get {
            if let str = UserDefaults.standard.value(forKey: "ClashWebViewContoller.lastSize") as? String {
                return NSSizeFromString(str) as CGSize
            }
            return nil
        }
        set {
            if let size = newValue {
                UserDefaults.standard.set(NSStringFromSize(size), forKey: "ClashWebViewContoller.lastSize")
            }
        }
    }

    let effectView = NSVisualEffectView()

    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: minSize))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupView()
        webview.uiDelegate = self
        webview.navigationDelegate = self

        webview.customUserAgent = "ClashX Runtime"
#if DEBUG
        if #available(macOS 13.3, *) {
            webview.isInspectable = true
        }
#endif
        webview.setValue(false, forKey: "drawsBackground")
        let script = WKUserScript(source: "console.log(\"dashboard loaded\")", injectionTime: .atDocumentStart, forMainFrameOnly: false)

        webview.configuration.userContentController.addUserScript(script)
        if UserDefaults.standard.string(forKey: "webviewUrl").flatMap(URL.init(string:)) == nil {
            webview.configuration.userContentController.addUserScript(
                WKUserScript(source: DashboardLaunchURL.refreshZashboardCredential,
                             injectionTime: .atDocumentStart, forMainFrameOnly: true)
            )
        }


        webview.configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")

        NotificationCenter.default.rx.notification(.configFileChange).bind {
            [weak self] _ in
			self?.webview.reload()
        }.disposed(by: disposeBag)

        NotificationCenter.default.rx.notification(.reloadDashboard)
            .observe(on: MainScheduler.instance)
            .bind { [weak self] _ in
                self?.loadWebRecourses()
            }.disposed(by: disposeBag)

        loadWebRecourses()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        view.window?.titleVisibility = .hidden
        view.window?.titlebarAppearsTransparent = false
        view.window?.styleMask.insert(.fullSizeContentView)

        view.window?.isOpaque = false
        view.window?.backgroundColor = NSColor.clear
		view.window?.styleMask.insert(.closable)
		view.window?.styleMask.insert(.resizable)
		view.window?.styleMask.insert(.miniaturizable)
        view.wantsLayer = true
        view.layer?.cornerRadius = 10

        view.window?.minSize = minSize
        if let lastSize = lastSize, lastSize != .zero {
            view.window?.setContentSize(lastSize)
        }
        view.window?.center()
        if NSApp.activationPolicy() == .accessory {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func setupView() {
        view.addSubview(effectView)
        view.addSubview(webview)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        effectView.frame = view.bounds
        webview.frame = view.bounds
    }

    func loadWebRecourses() {
        // defaults write com.west2online.ClashX webviewUrl "your url"
        let cm = ConfigManager.shared
        let localURL = DashboardLaunchURL.local(port: cm.apiPort, secret: cm.apiSecret,
                                                dashboard: ConfigManager.webDashboard)
        let customURL = UserDefaults.standard.string(forKey: "webviewUrl").flatMap(URL.init(string:))
        if let url = customURL ?? localURL {
            if url == loadedDashboardURL, webview.url != nil {
                // Keep the current tab/fragment if the controller is unchanged.
                webview.reload()
            } else {
                loadedDashboardURL = url
                // A core restart may have picked a different port or credential.
                webview.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 0))
            }
            return
        }
        Logger.log("load dashboard url fail", level: .error)
    }

    deinit {
        NSApp.setActivationPolicy(.accessory)
    }
}


extension ClashWebViewContoller: WKUIDelegate, WKNavigationDelegate {
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Logger.log("[dashboard] webview crashed", level: .error)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {}

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Dashboard URLs may contain controller credentials. Never log them.
        Logger.log("[dashboard] navigation requested", level: .debug)
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Logger.log("[dashboard] navigation finished", level: .info)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let failure = error as NSError
        // NSError descriptions and userInfo may also contain the request URL.
        Logger.log("[dashboard] navigation failed: \(failure.domain) (\(failure.code))", level: .error)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

class CustomWKWebView: WKWebView {
    var dragableAreaHeight: CGFloat = 30
    let alwaysDragableLeftAreaWidth: CGFloat = 150

    private func isInDargArea(with event: NSEvent?) -> Bool {
        guard let event = event else { return false }
        let x = event.locationInWindow.x
        let y = (window?.frame.size.height ?? 0) - event.locationInWindow.y
        return x < alwaysDragableLeftAreaWidth || y < dragableAreaHeight
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        if isInDargArea(with: event) {
            return true
        }
        return super.acceptsFirstMouse(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if isInDargArea(with: event) {
            window?.performDrag(with: event)
        }
    }
}
