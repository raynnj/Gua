import AppKit
import Foundation
import WebKit

/// 后台异步读取并进程内缓存本地 `aliyun-rts-sdk.js`，避免阻塞主线程。
private actor BundledRtsSdkCache {
    static let shared = BundledRtsSdkCache()
    private var loaded = false
    private var cachedScript: String?

    func loadScript() -> String? {
        if loaded {
            return cachedScript
        }
        loaded = true
        if let localJsUrl = Bundle.main.url(forResource: "aliyun-rts-sdk", withExtension: "js"),
           let jsText = try? String(contentsOf: localJsUrl, encoding: .utf8),
           jsText.utf8.count >= 50_000 {
            cachedScript = jsText
        } else {
            cachedScript = nil
        }
        return cachedScript
    }
}

@MainActor
private final class OnceAction {
    private var action: (@MainActor () -> Void)?

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    func run() {
        let block = action
        action = nil
        block?()
    }
}

/// macOS 原生 SwiftUI 端的低延时直播播放器：
/// - 借助系统原生 WebKit (WKWebView) 内建媒体引擎与 VideoToolbox 硬解播放直播流
/// - 与语音引擎通过 macOS CoreAudio 天然多路混音，独立控制直播音量与静音
@MainActor
public final class MacWebRtsLivePlayer: NSObject, LiveStreamPlayer, WKNavigationDelegate {
    private static let fallbackCdnUrl = "https://g.alicdn.com/apsara-media-box/imp-web-rts-sdk/2.15.0/aliyun-rts-sdk.js"
    private static let logMessageHandlerName = "guaLog"
    fileprivate static let errorMessageHandlerName = "guaError"

    public var onPlaybackError: (@MainActor (String) -> Void)?

    private let diagLogger = AsyncDiagLogger()
    private var webView: WKWebView?
    private weak var containerView: NSView?
    private var pageLoaded = false
    private var isReleased = false
    private var webViewGeneration: UInt64 = 0
    private var webViewLoadTask: Task<Void, Never>?
    private var pendingUrl: String?
    private var lastDispatchedUrl: String?
    private var currentVolume: Float = 0.65
    private var currentMuted: Bool = false

    public override init() {
        super.init()
    }

    public func attachView(_ view: PlatformView?) {
        guard !isReleased else { return }
        containerView = view
        guard let view else {
            webView?.removeFromSuperview()
            return
        }
        if let wv = webView {
            pinWebView(wv, into: view)
            dispatchPlayIfReady()
        } else {
            prepareWebViewIfNeeded()
        }
    }

    public func start(url: String, volume: Float, muted: Bool) {
        guard !isReleased else { return }
        currentVolume = min(max(volume, 0), 1)
        currentMuted = muted
        pendingUrl = url
        lastDispatchedUrl = nil
        appendDiagnosticLog("start requested url=\(Self.sanitizeUrlForLog(url)) vol=\(currentVolume) muted=\(currentMuted)")

        if let wv = webView {
            if let containerView {
                pinWebView(wv, into: containerView)
            }
            dispatchPlayIfReady()
        } else {
            prepareWebViewIfNeeded()
        }
    }

    public func stop() {
        pendingUrl = nil
        lastDispatchedUrl = nil
        if pageLoaded {
            webView?.evaluateJavaScript("void (window.guaStop && window.guaStop());", completionHandler: nil)
        }
    }

    public func setVolume(_ volume: Float) {
        currentVolume = min(max(volume, 0), 1)
        if pageLoaded {
            webView?.evaluateJavaScript(
                "void (window.guaSetVolume && window.guaSetVolume(\(currentVolume)));",
                completionHandler: nil
            )
        }
    }

    public func setMuted(_ muted: Bool) {
        currentMuted = muted
        if pageLoaded {
            webView?.evaluateJavaScript(
                "void (window.guaSetMuted && window.guaSetMuted(\(muted ? "true" : "false")));",
                completionHandler: nil
            )
        }
    }

    public func releasePlayer() {
        isReleased = true
        webViewGeneration &+= 1
        webViewLoadTask?.cancel()
        webViewLoadTask = nil
        pendingUrl = nil
        lastDispatchedUrl = nil
        containerView = nil
        onPlaybackError = nil

        guard let wv = webView else {
            pageLoaded = false
            diagLogger.close()
            return
        }
        webView = nil
        let wasLoaded = pageLoaded
        pageLoaded = false
        wv.navigationDelegate = nil

        let logger = diagLogger
        let teardownOnce = OnceAction {
            wv.stopLoading()
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.logMessageHandlerName)
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.errorMessageHandlerName)
            wv.configuration.userContentController.removeAllUserScripts()
            wv.loadHTMLString("", baseURL: nil)
            wv.removeFromSuperview()
            logger.close()
        }

        if wasLoaded {
            // 等待 guaStop() 执行回调（或 250ms 兜底超时）后再销毁页面，确保 WebRTC 连接有序释放
            wv.evaluateJavaScript("void (window.guaStop && window.guaStop());") { _, _ in
                Task { @MainActor in
                    teardownOnce.run()
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                teardownOnce.run()
            }
        } else {
            teardownOnce.run()
        }
    }

    private func teardownWebViewNow() {
        webViewGeneration &+= 1
        webViewLoadTask?.cancel()
        webViewLoadTask = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.logMessageHandlerName)
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.errorMessageHandlerName)
            wv.configuration.userContentController.removeAllUserScripts()
            wv.loadHTMLString("", baseURL: nil)
            wv.removeFromSuperview()
        }
        webView = nil
        pageLoaded = false
    }

    private func pinWebView(_ wv: WKWebView, into view: NSView) {
        guard wv.superview !== view else { return }
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        view.layoutSubtreeIfNeeded()
    }

    private func prepareWebViewIfNeeded() {
        guard webView == nil, webViewLoadTask == nil, !isReleased else { return }
        webViewGeneration &+= 1
        let expectedGen = webViewGeneration

        webViewLoadTask = Task { @MainActor [weak self] in
            let localScript = await BundledRtsSdkCache.shared.loadScript()
            guard let self,
                  !Task.isCancelled,
                  !self.isReleased,
                  self.webViewGeneration == expectedGen,
                  self.webView == nil else {
                return
            }
            self.webViewLoadTask = nil
            self.createWebView(localSdkScript: localScript)
        }
    }

    private func createWebView(localSdkScript: String?) {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = false

        let userContentController = WKUserContentController()
        let proxy = ScriptMessageProxy(owner: self)
        userContentController.add(proxy, name: Self.logMessageHandlerName)
        userContentController.add(proxy, name: Self.errorMessageHandlerName)

        let injectedLocalSdk: Bool
        if let jsText = localSdkScript {
            let script = WKUserScript(
                source: jsText,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            userContentController.addUserScript(script)
            injectedLocalSdk = true
            appendDiagnosticLog("loaded cached aliyun-rts-sdk.js (\(jsText.utf8.count) bytes)")
        } else {
            injectedLocalSdk = false
            appendDiagnosticLog("bundled aliyun-rts-sdk.js unavailable; falling back to CDN \(Self.fallbackCdnUrl)")
        }
        config.userContentController = userContentController

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        wv.wantsLayer = true
        wv.layer?.backgroundColor = NSColor.black.cgColor
        webView = wv

        if let containerView {
            pinWebView(wv, into: containerView)
        }

        let html = buildPlayerHTML(useCdnFallback: !injectedLocalSdk)
        wv.loadHTMLString(html, baseURL: URL(string: "https://gua.local/"))
    }

    private func dispatchPlayIfReady() {
        guard pageLoaded,
              containerView != nil,
              let url = pendingUrl,
              webView != nil else {
            return
        }
        if lastDispatchedUrl == url {
            webView?.evaluateJavaScript("void (window.guaEnsurePlaying && window.guaEnsurePlaying());", completionHandler: nil)
            return
        }
        lastDispatchedUrl = url
        dispatchPlay(url: url, volume: currentVolume, muted: currentMuted)
    }

    private func dispatchPlay(url: String, volume: Float, muted: Bool) {
        guard let encoded = try? JSONEncoder().encode(url),
              let urlLiteral = String(data: encoded, encoding: .utf8) else {
            return
        }
        // 使用 void(...) 包裹 async 函数调用，避免 evaluateJavaScript 因返回 Promise 报错
        let js = "void (window.guaPlay && window.guaPlay(\(urlLiteral), \(volume), \(muted ? "true" : "false")));"
        webView?.evaluateJavaScript(js) { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.appendDiagnosticLog("evaluateJavaScript(guaPlay) error: \(error.localizedDescription)")
                }
            }
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        pageLoaded = true
        appendDiagnosticLog("WKWebView didFinish navigation")
        dispatchPlayIfReady()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        appendDiagnosticLog("WKWebView didFail navigation: \(error.localizedDescription)")
        pendingUrl = nil
        lastDispatchedUrl = nil
        teardownWebViewNow()
        onPlaybackError?("直播画面加载失败，请稍后重试")
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        appendDiagnosticLog("WKWebView didFailProvisionalNavigation: \(error.localizedDescription)")
        pendingUrl = nil
        lastDispatchedUrl = nil
        teardownWebViewNow()
        onPlaybackError?("直播画面加载失败，请稍后重试")
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        appendDiagnosticLog("WKWebView webContentProcessDidTerminate")
        let hadPending = pendingUrl != nil
        pendingUrl = nil
        lastDispatchedUrl = nil
        teardownWebViewNow()
        if !isReleased && hadPending {
            onPlaybackError?("直播画面渲染异常，请稍后重试")
        }
    }

    fileprivate func handleScriptLog(_ message: String) {
        appendDiagnosticLog("JS: \(message)")
    }

    fileprivate func handleScriptError(_ message: String) {
        appendDiagnosticLog("JS ERROR: \(message)")
        guard !isReleased, pendingUrl != nil else { return }
        pendingUrl = nil
        lastDispatchedUrl = nil
        onPlaybackError?("直播画面加载失败，请稍后重试")
    }

    private static func sanitizeUrlForLog(_ raw: String) -> String {
        guard let idx = raw.firstIndex(of: "?") else { return raw }
        return String(raw[..<idx]) + "?<redacted>"
    }

    private func appendDiagnosticLog(_ line: String) {
        diagLogger.log(line)
    }

    private func buildPlayerHTML(useCdnFallback: Bool) -> String {
        let sdkScriptTag = useCdnFallback
            ? "<script src=\"\(Self.fallbackCdnUrl)\"></script>"
            : ""

        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8" />
          <style>
            html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
            video { width: 100%; height: 100%; object-fit: contain; background: #000; display: block; }
          </style>
          \(sdkScriptTag)
        </head>
        <body>
          <video id="v" autoplay playsinline></video>
          <script>
            (function() {
              const videoEl = document.getElementById('v');
              let client = null;
              let playSeq = 0;
              let currentVolume = 0.65;
              let currentMuted = false;

              function log(msg) {
                try {
                  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.guaLog) {
                    window.webkit.messageHandlers.guaLog.postMessage(String(msg));
                  }
                } catch (_) {}
              }

              function reportError(msg) {
                try {
                  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.guaError) {
                    window.webkit.messageHandlers.guaError.postMessage(String(msg));
                  }
                } catch (_) {}
              }

              function sanitizeUrl(u) {
                const s = String(u || '');
                const i = s.indexOf('?');
                return i >= 0 ? s.slice(0, i) + '?<redacted>' : s;
              }

              function resolveSdk() {
                if (window.AliRTS && typeof window.AliRTS.createClient === 'function') return window.AliRTS;
                if (window.AliRTS && window.AliRTS.AliRTS && typeof window.AliRTS.AliRTS.createClient === 'function') return window.AliRTS.AliRTS;
                return null;
              }

              videoEl.addEventListener('loadedmetadata', function() {
                log('video loadedmetadata ' + videoEl.videoWidth + 'x' + videoEl.videoHeight);
              });
              videoEl.addEventListener('playing', function() {
                log('video playing ' + videoEl.videoWidth + 'x' + videoEl.videoHeight);
              });
              videoEl.addEventListener('resize', function() {
                log('video resize ' + videoEl.videoWidth + 'x' + videoEl.videoHeight);
              });
              videoEl.addEventListener('error', function() {
                if (!videoEl.srcObject) return;
                const err = videoEl.error;
                const detail = 'video error code=' + (err ? err.code : 'unknown') + ' msg=' + (err ? err.message : '');
                log(detail);
                reportError(detail);
              });

              function disposeClient(c) {
                if (!c) return;
                try { c.unsubscribe(); } catch (_) {}
                try { c.dispose(); } catch (_) {}
              }

              window.guaEnsurePlaying = function() {
                if (videoEl && videoEl.srcObject && videoEl.paused) {
                  const p = videoEl.play();
                  if (p && typeof p.catch === 'function') {
                    p.catch(function(e) { log('ensurePlaying failed: ' + (e && e.message ? e.message : e)); });
                  }
                }
              };

              window.guaStop = function() {
                playSeq++;
                disposeClient(client);
                client = null;
                videoEl.srcObject = null;
              };

              window.guaSetVolume = function(vol) {
                currentVolume = Math.max(0, Math.min(1, Number(vol) || 0));
                if (!currentMuted) videoEl.volume = currentVolume;
              };

              window.guaSetMuted = function(muted) {
                currentMuted = Boolean(muted);
                videoEl.muted = currentMuted;
                videoEl.volume = currentMuted ? 0 : currentVolume;
              };

              window.guaPlay = async function(url, vol, muted) {
                window.guaStop();
                const seq = ++playSeq;
                currentVolume = Math.max(0, Math.min(1, Number(vol) || 0));
                currentMuted = Boolean(muted);
                videoEl.muted = currentMuted;
                videoEl.volume = currentMuted ? 0 : currentVolume;

                const SDK = resolveSdk();
                if (!SDK) {
                  log('AliRTS SDK missing (window.AliRTS=' + typeof window.AliRTS + ')');
                  reportError('AliRTS SDK missing');
                  return;
                }
                log('subscribe start url=' + sanitizeUrl(url));
                let c = null;
                try {
                  c = SDK.createClient();
                  client = c;
                  if (typeof c.on === 'function') {
                    c.on('onError', function(err) {
                      if (playSeq !== seq || client !== c) return;
                      log('client onError: ' + JSON.stringify(err || {}));
                      reportError('client onError');
                    });
                    c.on('onConnectStatusChange', function(ev) {
                      if (playSeq !== seq || client !== c) return;
                      log('connectStatus: ' + JSON.stringify(ev || {}));
                    });
                  }
                  const remoteStream = await c.subscribe(url);
                  if (playSeq !== seq || client !== c) {
                    disposeClient(c);
                    return;
                  }
                  const ms = remoteStream && remoteStream.mediaStream ? remoteStream.mediaStream : null;
                  const vTracks = ms && typeof ms.getVideoTracks === 'function' ? ms.getVideoTracks().length : -1;
                  const aTracks = ms && typeof ms.getAudioTracks === 'function' ? ms.getAudioTracks().length : -1;
                  log('subscribe resolved videoTracks=' + vTracks + ' audioTracks=' + aTracks);

                  remoteStream.play(videoEl);
                  videoEl.muted = currentMuted;
                  videoEl.volume = currentMuted ? 0 : currentVolume;
                  const playPromise = videoEl.play();
                  if (playPromise && typeof playPromise.catch === 'function') {
                    playPromise.catch(function(err) {
                      if (playSeq !== seq || client !== c) return;
                      log('videoEl.play() rejected: ' + (err && err.name ? err.name + ': ' + err.message : err));
                      if (err && err.name === 'NotAllowedError' && !videoEl.muted) {
                        currentMuted = true;
                        videoEl.muted = true;
                        videoEl.volume = 0;
                        const retry = videoEl.play();
                        if (retry && typeof retry.catch === 'function') {
                          retry.catch(function(e2) {
                            log('muted retry play failed: ' + (e2 && e2.message ? e2.message : e2));
                          });
                        }
                      }
                    });
                  }
                } catch (err) {
                  log('subscribe failed: ' + (err && err.message ? err.message : JSON.stringify(err || {})));
                  if (playSeq === seq && client === c) {
                    window.guaStop();
                    reportError('subscribe failed');
                  } else {
                    disposeClient(c);
                  }
                }
              };

              log('player page ready sdk=' + (resolveSdk() ? 'ok' : 'missing'));
            })();
          </script>
        </body>
        </html>
        """
    }
}

@MainActor
private final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    private weak var owner: MacWebRtsLivePlayer?

    init(owner: MacWebRtsLivePlayer) {
        self.owner = owner
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == MacWebRtsLivePlayer.errorMessageHandlerName {
            owner?.handleScriptError(String(describing: message.body))
        } else {
            owner?.handleScriptLog(String(describing: message.body))
        }
    }
}

/// 后台串行诊断日志记录器：复用单个 ISO8601DateFormatter 与长驻 FileHandle，超 512 KB 自动截断轮转并脱敏 auth_key。
private final class AsyncDiagLogger: @unchecked Sendable {
    private static let maxLogBytes: UInt64 = 512 * 1024
    private static let authKeyRegex = try? NSRegularExpression(
        pattern: #"auth_key=[^&\s"']+"#,
        options: [.caseInsensitive]
    )

    private let queue = DispatchQueue(label: "com.gua.macos.live.diaglog", qos: .utility)
    private let formatter = ISO8601DateFormatter()
    private var fileHandle: FileHandle?
    private var currentSize: UInt64 = 0

    deinit {
        if let handle = fileHandle {
            try? handle.close()
        }
    }

    func log(_ rawLine: String) {
        let now = Date()
        queue.async { [weak self] in
            self?.writeOnQueue(rawLine, timestamp: now)
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self else { return }
            if let handle = self.fileHandle {
                try? handle.close()
                self.fileHandle = nil
            }
            self.currentSize = 0
        }
    }

    private func writeOnQueue(_ rawLine: String, timestamp: Date) {
        let redacted = Self.redactSensitiveTokens(rawLine)
        let entry = "[\(formatter.string(from: timestamp))] \(redacted)\n"
        guard let data = entry.data(using: .utf8) else { return }
        guard let handle = ensureHandle() else { return }

        do {
            if currentSize + UInt64(data.count) > Self.maxLogBytes {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                currentSize = 0
            }
            try handle.write(contentsOf: data)
            currentSize += UInt64(data.count)
        } catch {
            try? handle.close()
            fileHandle = nil
            currentSize = 0
        }
    }

    private func ensureHandle() -> FileHandle? {
        if let existing = fileHandle {
            return existing
        }
        guard let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/Gua", isDirectory: true) else {
            return nil
        }
        do {
            try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
            let logFile = logsDir.appendingPathComponent("live.log")
            if !FileManager.default.fileExists(atPath: logFile.path) {
                FileManager.default.createFile(atPath: logFile.path, contents: nil)
            }
            let handle = try FileHandle(forUpdating: logFile)
            let endOffset = try handle.seekToEnd()
            if endOffset > Self.maxLogBytes {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                currentSize = 0
            } else {
                currentSize = endOffset
            }
            fileHandle = handle
            return handle
        } catch {
            return nil
        }
    }

    private static func redactSensitiveTokens(_ text: String) -> String {
        guard let regex = authKeyRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "auth_key=<redacted>")
    }
}

@MainActor
public func makeLiveStreamPlayer() -> any LiveStreamPlayer {
    MacWebRtsLivePlayer()
}
