import AppKit
import Foundation
import WebKit

/// macOS 原生 SwiftUI 端的低延时直播播放器：
/// - 借助系统原生 WebKit (WKWebView) 内建媒体引擎与 VideoToolbox 硬解播放直播流
/// - 与语音引擎通过 macOS CoreAudio 天然多路混音，独立控制直播音量与静音
@MainActor
public final class MacWebRtsLivePlayer: NSObject, LiveStreamPlayer, WKNavigationDelegate {
    private var webView: WKWebView?
    private weak var containerView: NSView?
    private var pageLoaded = false
    private var pendingUrl: String?
    private var currentVolume: Float = 0.65
    private var currentMuted: Bool = false

    public override init() {
        super.init()
    }

    public func attachView(_ view: PlatformView?) {
        containerView = view
        guard let view else {
            webView?.removeFromSuperview()
            return
        }
        let wv = ensureWebView()
        if wv.superview !== view {
            wv.removeFromSuperview()
            wv.frame = view.bounds
            wv.autoresizingMask = [.width, .height]
            view.addSubview(wv)
        }
    }

    public func start(url: String, volume: Float, muted: Bool) {
        currentVolume = min(max(volume, 0), 1)
        currentMuted = muted
        pendingUrl = url

        let wv = ensureWebView()
        if let containerView, wv.superview !== containerView {
            wv.frame = containerView.bounds
            wv.autoresizingMask = [.width, .height]
            containerView.addSubview(wv)
        }

        if pageLoaded {
            dispatchPlay(url: url, volume: currentVolume, muted: currentMuted)
        }
    }

    public func stop() {
        pendingUrl = nil
        if pageLoaded {
            webView?.evaluateJavaScript("window.guaStop && window.guaStop();", completionHandler: nil)
        }
    }

    public func setVolume(_ volume: Float) {
        currentVolume = min(max(volume, 0), 1)
        if pageLoaded {
            webView?.evaluateJavaScript(
                "window.guaSetVolume && window.guaSetVolume(\(currentVolume));",
                completionHandler: nil
            )
        }
    }

    public func setMuted(_ muted: Bool) {
        currentMuted = muted
        if pageLoaded {
            webView?.evaluateJavaScript(
                "window.guaSetMuted && window.guaSetMuted(\(muted ? "true" : "false"));",
                completionHandler: nil
            )
        }
    }

    public func releasePlayer() {
        stop()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        containerView = nil
        pageLoaded = false
    }

    private func ensureWebView() -> WKWebView {
        if let existing = webView {
            return existing
        }
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = false

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        wv.wantsLayer = true
        wv.layer?.backgroundColor = NSColor.black.cgColor
        webView = wv

        let html = buildPlayerHTML()
        wv.loadHTMLString(html, baseURL: URL(string: "https://gua.local/"))
        return wv
    }

    private func dispatchPlay(url: String, volume: Float, muted: Bool) {
        guard let encoded = try? JSONEncoder().encode(url),
              let urlLiteral = String(data: encoded, encoding: .utf8) else {
            return
        }
        let js = "window.guaPlay && window.guaPlay(\(urlLiteral), \(volume), \(muted ? "true" : "false"));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        if let url = pendingUrl {
            dispatchPlay(url: url, volume: currentVolume, muted: currentMuted)
        }
    }

    private func buildPlayerHTML() -> String {
        let sdkScriptTag: String
        if let localJsUrl = Bundle.main.url(forResource: "aliyun-rts-sdk", withExtension: "js"),
           let jsText = try? String(contentsOf: localJsUrl, encoding: .utf8),
           !jsText.isEmpty {
            let safeJs = jsText.replacingOccurrences(of: "</script>", with: "<\\/script>")
            sdkScriptTag = "<script>\(safeJs)</script>"
        } else {
            sdkScriptTag = "<script src=\"https://g.alicdn.com/apsara-media-box/imp-web-rts-sdk/2.2.10/aliyun-rts-sdk.js\"></script>"
        }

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

              function disposeClient(c) {
                if (!c) return;
                try { c.unsubscribe(); } catch (_) {}
                try { c.dispose(); } catch (_) {}
              }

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

                const SDK = window.AliRTS;
                if (!SDK || typeof SDK.createClient !== 'function') return;
                const c = SDK.createClient();
                client = c;
                try {
                  const remoteStream = await c.subscribe(url);
                  if (playSeq !== seq || client !== c) {
                    disposeClient(c);
                    return;
                  }
                  remoteStream.play(videoEl);
                  videoEl.muted = currentMuted;
                  videoEl.volume = currentMuted ? 0 : currentVolume;
                } catch (_) {
                  if (playSeq === seq && client === c) {
                    window.guaStop();
                  } else {
                    disposeClient(c);
                  }
                }
              };
            })();
          </script>
        </body>
        </html>
        """
    }
}

@MainActor
public func makeLiveStreamPlayer() -> any LiveStreamPlayer {
    MacWebRtsLivePlayer()
}
