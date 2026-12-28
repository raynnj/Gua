import Foundation
import SwiftUI
import WebKit

/// 将 Bundle 内 `SharedWeb/` 目录映射为 `gua-local://app/` 同源资源，供离线小游戏加载 ES Module 与 SVG 头像。
private final class GuaLocalSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "gua-local"
    private let rootUrl: URL?

    override init() {
        self.rootUrl = Bundle.main.resourceURL?
            .appendingPathComponent("SharedWeb", isDirectory: true)
            .standardizedFileURL
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let rootUrl,
              let requestUrl = urlSchemeTask.request.url else {
            finishNotFound(urlSchemeTask)
            return
        }

        let rawPath = requestUrl.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relativePath = rawPath.isEmpty ? "games/manifest.json" : rawPath
        let targetUrl = rootUrl.appendingPathComponent(relativePath).standardizedFileURL

        guard targetUrl.path.hasPrefix(rootUrl.path),
              let data = try? Data(contentsOf: targetUrl) else {
            finishNotFound(urlSchemeTask)
            return
        }

        let mime = Self.mimeType(for: targetUrl.pathExtension.lowercased())
        let response = HTTPURLResponse(
            url: requestUrl,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Cache-Control": "no-cache",
                "Access-Control-Allow-Origin": "*"
            ]
        )!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    private func finishNotFound(_ task: any WKURLSchemeTask) {
        if let url = task.request.url,
           let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil) {
            task.didReceive(resp)
            task.didReceive(Data())
            task.didFinish()
        } else {
            task.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
        }
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "jpg", "jpeg": return "image/jpeg"
        default: return "application/octet-stream"
        }
    }
}

/// 防止 WKUserContentController 强引用 Coordinator 导致内存泄漏的弱代理。
private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
public final class GuaGameWebCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    static let messageHandlerName = "guaGame"

    weak var webView: WKWebView?
    var loadedSid: String?
    var onInboundMessage: (String) -> Void
    private var outboundToken: UUID?
    private weak var boundViewModel: RoomViewModel?

    init(viewModel: RoomViewModel, onInboundMessage: @escaping (String) -> Void) {
        self.boundViewModel = viewModel
        self.onInboundMessage = onInboundMessage
        super.init()
        self.outboundToken = viewModel.addGameWebOutboundHandler { [weak self] json in
            self?.deliverToWeb(json)
        }
    }

    deinit {
        if let token = outboundToken, let vm = boundViewModel {
            Task { @MainActor in
                vm.removeGameWebOutboundHandler(token)
            }
        }
    }

    func cleanup() {
        if let token = outboundToken, let vm = boundViewModel {
            vm.removeGameWebOutboundHandler(token)
            outboundToken = nil
        }
        if let wv = webView {
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            wv.stopLoading()
            wv.loadHTMLString("", baseURL: nil)
        }
        webView = nil
        loadedSid = nil
    }

    func loadIfNeeded(sid: String, entryPath: String) {
        guard loadedSid != sid, let webView else { return }
        loadedSid = sid
        let cleanEntry = entryPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let url = URL(string: "\(GuaLocalSchemeHandler.scheme)://app/games/\(cleanEntry)") {
            webView.load(URLRequest(url: url))
        }
    }

    func deliverToWeb(_ json: String) {
        guard let webView else { return }
        webView.callAsyncJavaScript(
            "window.__guaOnNativeMessage && window.__guaOnNativeMessage(msg)",
            arguments: ["msg": json],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.messageHandlerName else { return }
        if let text = message.body as? String {
            onInboundMessage(text)
        } else if let obj = message.body as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let text = String(data: data, encoding: .utf8) {
            onInboundMessage(text)
        }
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        if scheme == GuaLocalSchemeHandler.scheme || scheme == "about" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        // 严禁小游戏网页申请麦克风/摄像头权限，确保 ARTC 语音通道纯净
        decisionHandler(.deny)
    }
}

private func makeConfiguredGameWebView(coordinator: GuaGameWebCoordinator) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.setURLSchemeHandler(GuaLocalSchemeHandler(), forURLScheme: GuaLocalSchemeHandler.scheme)
    config.userContentController.add(
        WeakScriptMessageProxy(target: coordinator),
        name: GuaGameWebCoordinator.messageHandlerName
    )
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    #if os(iOS)
    config.allowsInlineMediaPlayback = true
    #endif

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = coordinator
    webView.uiDelegate = coordinator
    #if os(iOS)
    webView.isOpaque = false
    webView.backgroundColor = UIColor(red: 0x0D / 255.0, green: 0x0F / 255.0, blue: 0x16 / 255.0, alpha: 1)
    webView.scrollView.bounces = false
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    #elseif os(macOS)
    webView.setValue(false, forKey: "drawsBackground")
    #endif
    coordinator.webView = webView
    return webView
}

#if os(iOS)
public struct GuaGameWebView: UIViewRepresentable {
    public let viewModel: RoomViewModel
    public let sid: String
    public let entryPath: String

    public init(viewModel: RoomViewModel, sid: String, entryPath: String) {
        self.viewModel = viewModel
        self.sid = sid
        self.entryPath = entryPath
    }

    public func makeCoordinator() -> GuaGameWebCoordinator {
        GuaGameWebCoordinator(viewModel: viewModel) { raw in
            viewModel.handleGameWebMessage(raw)
        }
    }

    public func makeUIView(context: Context) -> WKWebView {
        let webView = makeConfiguredGameWebView(coordinator: context.coordinator)
        context.coordinator.loadIfNeeded(sid: sid, entryPath: entryPath)
        return webView
    }

    public func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.loadIfNeeded(sid: sid, entryPath: entryPath)
    }

    public static func dismantleUIView(_ uiView: WKWebView, coordinator: GuaGameWebCoordinator) {
        coordinator.cleanup()
    }
}
#elseif os(macOS)
public struct GuaGameWebView: NSViewRepresentable {
    public let viewModel: RoomViewModel
    public let sid: String
    public let entryPath: String

    public init(viewModel: RoomViewModel, sid: String, entryPath: String) {
        self.viewModel = viewModel
        self.sid = sid
        self.entryPath = entryPath
    }

    public func makeCoordinator() -> GuaGameWebCoordinator {
        GuaGameWebCoordinator(viewModel: viewModel) { raw in
            viewModel.handleGameWebMessage(raw)
        }
    }

    public func makeNSView(context: Context) -> WKWebView {
        let webView = makeConfiguredGameWebView(coordinator: context.coordinator)
        context.coordinator.loadIfNeeded(sid: sid, entryPath: entryPath)
        return webView
    }

    public func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.loadIfNeeded(sid: sid, entryPath: entryPath)
    }

    public static func dismantleNSView(_ nsView: WKWebView, coordinator: GuaGameWebCoordinator) {
        coordinator.cleanup()
    }
}
#endif
