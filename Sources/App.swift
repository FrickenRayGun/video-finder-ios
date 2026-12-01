import SwiftUI
import WebKit
import AVFoundation
import AVKit
import MediaPlayer
import UIKit

// MARK: - App Entry & Orientation Delegate

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }
}

@main
struct VideoFinderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        } catch {
            // Non-fatal; playback continues with default session.
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Native Player Request Model

struct NativeVideoRequest: Equatable {
    let id = UUID()
    let url: URL
    let title: String
    let startTime: Double
    let headers: [String: String]

    static func == (lhs: NativeVideoRequest, rhs: NativeVideoRequest) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Weak Script Message Proxy (Avoids WKUserContentController Retain Cycle)

final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - WebView Store & JS Bridge

final class WebViewStore: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var showSettings = false

    let webView: WKWebView
    var onOpenNativePlayer: ((NativeVideoRequest) -> Void)?

    private let refreshControl = UIRefreshControl()
    private var lastRequestedURL: String = ""
    private var nativePlayerEnabled: Bool

    private static let handlerName = "openNativePlayer"

    init(initialURL: String, matchFirefoxUA: Bool, useNativePlayer: Bool) {
        self.nativePlayerEnabled = useNativePlayer

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        if matchFirefoxUA {
            config.applicationNameForUserAgent = "FxiOS/130.0"
        }

        let userContentController = WKUserContentController()
        let bridgeScript = WKUserScript(
            source: Self.makeBridgeScript(enabled: useNativePlayer),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        userContentController.addUserScript(bridgeScript)
        config.userContentController = userContentController

        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        userContentController.add(WeakScriptMessageHandler(delegate: self), name: Self.handlerName)

        let bgColor = UIColor(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0, alpha: 1.0)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = bgColor
        webView.scrollView.backgroundColor = bgColor
        webView.scrollView.bounces = true
        webView.scrollView.alwaysBounceVertical = true

        refreshControl.tintColor = .white
        refreshControl.addTarget(self, action: #selector(handlePullToRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refreshControl

        // 3-finger double-tap opens Settings anytime, even when connected.
        let settingsTap = UITapGestureRecognizer(target: self, action: #selector(openSettingsFromGesture))
        settingsTap.numberOfTouchesRequired = 3
        settingsTap.numberOfTapsRequired = 2
        settingsTap.cancelsTouchesInView = false
        settingsTap.delegate = self
        webView.addGestureRecognizer(settingsTap)

        load(urlString: initialURL)
    }

    deinit {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
    }

    private static func makeBridgeScript(enabled: Bool) -> String {
        let initialFlag = enabled ? "true" : "false"
        return #"""
        (function() {
          if (window.__vfNativeBridgeInstalled) return;
          window.__vfNativeBridgeInstalled = true;
          window.__vfNativePlayerEnabled = \#(initialFlag);
          window.__vfLastVideoEl = null;

          let capturedToken = '';
          let lastHandoffAt = 0;

          // Passively capture X-Finder-Token from outgoing same-origin fetches without altering requests.
          const origFetch = window.fetch;
          if (typeof origFetch === 'function') {
            window.fetch = function(input, init) {
              try {
                const hdrs = init && init.headers;
                if (hdrs) {
                  if (typeof Headers !== 'undefined' && hdrs instanceof Headers) {
                    const t = hdrs.get('X-Finder-Token') || hdrs.get('x-finder-token');
                    if (t) capturedToken = String(t);
                  } else if (Array.isArray(hdrs)) {
                    for (const pair of hdrs) {
                      if (pair && String(pair[0]).toLowerCase() === 'x-finder-token' && pair[1]) {
                        capturedToken = String(pair[1]);
                      }
                    }
                  } else if (typeof hdrs === 'object') {
                    for (const k of Object.keys(hdrs)) {
                      if (k.toLowerCase() === 'x-finder-token' && hdrs[k]) {
                        capturedToken = String(hdrs[k]);
                      }
                    }
                  }
                }
              } catch (_) {}
              return origFetch.apply(this, arguments);
            };
          }

          function collectHeaders() {
            const out = {};
            try {
              if (typeof window.authHeaders === 'function') {
                const ah = window.authHeaders({});
                if (ah && typeof ah === 'object') {
                  for (const k of Object.keys(ah)) {
                    if (ah[k] != null && ah[k] !== '') out[k] = String(ah[k]);
                  }
                }
              }
            } catch (_) {}
            if (capturedToken && !out['X-Finder-Token']) {
              out['X-Finder-Token'] = capturedToken;
            }
            if (location.href) out['Referer'] = location.href;
            if (location.origin && location.origin !== 'null') out['Origin'] = location.origin;
            return out;
          }

          function resolveVideoURL(video) {
            if (!video) return '';
            let raw = video.currentSrc || video.getAttribute('src') || video.src || '';
            if (!raw) {
              const source = video.querySelector('source[src]');
              if (source) raw = source.getAttribute('src') || source.src || '';
            }
            if (!raw || raw.startsWith('blob:') || raw.startsWith('data:')) return '';
            try {
              return new URL(raw, location.href).href;
            } catch (_) {
              return raw;
            }
          }

          function resolveVideoTitle(video, url) {
            const candidates = [
              video.getAttribute('title'),
              video.dataset ? video.dataset.title : '',
              document.querySelector('#playerTitle, .player-title, .yt-watch-title, [data-video-title], main h1, dialog[open] h2, dialog[open] h1')?.textContent,
              document.title
            ];
            for (const c of candidates) {
              const txt = String(c || '').trim();
              if (txt && txt.toLowerCase() !== 'video finder') return txt;
            }
            try {
              const u = new URL(url);
              const seg = decodeURIComponent((u.pathname.split('/').pop() || '').replace(/\.[a-z0-9]{2,5}$/i, ''));
              if (seg) return seg;
            } catch (_) {}
            return 'Video';
          }

          function isMainPlayerVideo(video) {
            if (!(video instanceof HTMLVideoElement)) return false;
            if (video.dataset && video.dataset.vfBypassNative === '1') return false;
            // Skip tiny muted card hover previews.
            if (!video.controls && video.muted) {
              const rect = video.getBoundingClientRect ? video.getBoundingClientRect() : null;
              if (!rect || (rect.width < 280 && rect.height < 180)) return false;
            }
            return true;
          }

          function openNativeForVideo(video) {
            if (!window.__vfNativePlayerEnabled) return false;
            if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.openNativePlayer) {
              return false;
            }
            if (!isMainPlayerVideo(video)) return false;

            const now = Date.now();
            if (now - lastHandoffAt < 350) return false;

            const url = resolveVideoURL(video);
            if (!url) return false;

            lastHandoffAt = now;
            window.__vfLastVideoEl = video;

            const currentTime = Number.isFinite(video.currentTime) ? video.currentTime : 0;
            try { video.pause(); } catch (_) {}

            window.webkit.messageHandlers.openNativePlayer.postMessage({
              url: url,
              title: resolveVideoTitle(video, url),
              currentTime: currentTime,
              cookie: document.cookie || '',
              headers: collectHeaders()
            });
            return true;
          }

          window.__vfNativePlayerClosed = function(seconds, resumeInWeb) {
            const v = window.__vfLastVideoEl;
            if (!v || !v.isConnected) return;
            try {
              if (Number.isFinite(seconds) && seconds >= 0) {
                v.currentTime = seconds;
              }
              if (resumeInWeb) {
                v.dataset.vfBypassNative = '1';
                const p = v.play();
                if (p && typeof p.catch === 'function') p.catch(() => {});
              } else {
                v.pause();
              }
            } catch (_) {}
          };

          document.addEventListener('play', function(e) {
            const target = e.target;
            if (target instanceof HTMLVideoElement) {
              openNativeForVideo(target);
            }
          }, true);

          document.addEventListener('webkitbeginfullscreen', function(e) {
            const target = e.target;
            if (target instanceof HTMLVideoElement) {
              if (openNativeForVideo(target)) {
                try { target.webkitExitFullscreen && target.webkitExitFullscreen(); } catch (_) {}
              }
            }
          }, true);
        })();
        """#
    }

    func setNativePlayerEnabled(_ enabled: Bool) {
        nativePlayerEnabled = enabled
        let js = "window.__vfNativePlayerEnabled = \(enabled ? "true" : "false");"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func syncNativePlayerClosed(at seconds: Double, resumeInWeb: Bool) {
        let safeSec = seconds.isFinite && seconds >= 0 ? seconds : 0
        let js = "window.__vfNativePlayerClosed && window.__vfNativePlayerClosed(\(safeSec), \(resumeInWeb ? "true" : "false"));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func openSettingsFromGesture() {
        DispatchQueue.main.async {
            self.showSettings = true
        }
    }

    @objc private func handlePullToRefresh(_ sender: UIRefreshControl) {
        reloadOrLoadCurrent()
    }

    func normalizeURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "http://" + trimmed
        }
        guard let url = URL(string: trimmed), url.host != nil else { return nil }
        return url
    }

    func load(urlString: String) {
        lastRequestedURL = urlString
        guard let url = normalizeURL(urlString) else {
            DispatchQueue.main.async {
                self.isLoading = false
                self.refreshControl.endRefreshing()
                self.errorMessage = "Invalid server URL. Example: http://100.66.41.6:8766"
            }
            return
        }
        DispatchQueue.main.async {
            self.errorMessage = nil
            self.isLoading = true
        }
        let request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 20)
        webView.load(request)
    }

    func reloadOrLoadCurrent() {
        if webView.url != nil {
            DispatchQueue.main.async {
                self.errorMessage = nil
                self.isLoading = true
            }
            webView.reload()
        } else {
            load(urlString: lastRequestedURL)
        }
    }

    func clearCacheOnly(completion: @escaping () -> Void) {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    func clearAllSiteData(completion: @escaping () -> Void) {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async {
                completion()
            }
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.handlerName,
              nativePlayerEnabled,
              let body = message.body as? [String: Any],
              let rawURL = body["url"] as? String,
              let url = URL(string: rawURL) else {
            return
        }

        let title = (body["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (title?.isEmpty == false) ? title! : "Video"
        let startTime = body["currentTime"] as? Double ?? 0
        let jsCookie = (body["cookie"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var headers = body["headers"] as? [String: String] ?? [:]

        // Pull full WKHTTPCookieStore (including HttpOnly cookies) so AVURLAsset authenticates cleanly.
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self = self else { return }
            let host = (url.host ?? "").lowercased()
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.lowercased()
                if domain.hasPrefix(".") {
                    return host == String(domain.dropFirst()) || host.hasSuffix(domain)
                }
                return host == domain || host.hasSuffix("." + domain)
            }
            let cookieHeaders = HTTPCookie.requestHeaderFields(with: matching)
            if let storeCookie = cookieHeaders["Cookie"], !storeCookie.isEmpty {
                headers["Cookie"] = storeCookie
            } else if !jsCookie.isEmpty {
                headers["Cookie"] = jsCookie
            }

            let request = NativeVideoRequest(
                url: url,
                title: resolvedTitle,
                startTime: max(0, startTime),
                headers: headers
            )
            DispatchQueue.main.async {
                self.onOpenNativePlayer?(request)
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.isLoading = true
            self.errorMessage = nil
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        setNativePlayerEnabled(nativePlayerEnabled)
        DispatchQueue.main.async {
            self.isLoading = false
            self.errorMessage = nil
            self.refreshControl.endRefreshing()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        DispatchQueue.main.async {
            self.reloadOrLoadCurrent()
        }
    }

    private func handleNavigationError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        DispatchQueue.main.async {
            self.isLoading = false
            self.refreshControl.endRefreshing()
            self.errorMessage = error.localizedDescription
        }
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let targetURL = navigationAction.request.url else { return nil }
        if targetURL.host == webView.url?.host {
            webView.load(navigationAction.request)
        } else {
            UIApplication.shared.open(targetURL, options: [:], completionHandler: nil)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        guard let presenter = topViewController() else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let presenter = topViewController() else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        presenter.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        guard let presenter = topViewController() else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }

    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
        var vc = keyWindow?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Native AVPlayer Controller (PiP + Range Streaming + Remote Controls)

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }
}

final class NativePlayerController: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var activeRequest: NativeVideoRequest?
    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var bufferedDuration: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var showControls = true
    @Published var isPiPActive = false
    @Published var isPiPPossible = false
    @Published var isAspectFill = false
    @Published var isLandscape = false
    @Published var errorMessage: String?
    @Published var seekFeedbackText: String?
    @Published var seekFeedbackIsForward = true

    static let availableRates: [Float] = [1.0, 1.25, 1.5, 2.0]

    let player = AVPlayer()
    var onDismiss: ((Double, Bool) -> Void)?

    private weak var attachedLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservations: [NSKeyValueObservation] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var hideControlsWorkItem: DispatchWorkItem?
    private var seekFeedbackWorkItem: DispatchWorkItem?
    private var accumulatedSeekSeconds: Int = 0
    private var isScrubbing = false
    private var remoteCommandsConfigured = false

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        player.allowsExternalPlayback = true
        observePlayerState()
    }

    deinit {
        if let token = timeObserver {
            player.removeTimeObserver(token)
        }
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
    }

    func attach(playerLayer: AVPlayerLayer) {
        playerLayer.player = player
        playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect

        guard attachedLayer !== playerLayer else { return }
        attachedLayer = playerLayer

        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController = nil

        if AVPictureInPictureController.isPictureInPictureSupported(),
           let pip = AVPictureInPictureController(playerLayer: playerLayer) {
            pip.delegate = self
            pip.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = pip
            pipPossibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                DispatchQueue.main.async {
                    self?.isPiPPossible = ctrl.isPictureInPicturePossible
                }
            }
        } else {
            DispatchQueue.main.async {
                self.isPiPPossible = false
            }
        }
    }

    func open(_ request: NativeVideoRequest) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            // Continue playback even if session activation logs an error.
        }

        configureRemoteCommandsIfNeeded()
        clearItemObservers()

        DispatchQueue.main.async {
            self.activeRequest = request
            self.errorMessage = nil
            self.isBuffering = true
            self.isPiPActive = false
            self.currentTime = request.startTime
            self.duration = 0
            self.bufferedDuration = 0
            self.showControls = true
            self.isLandscape = self.currentSceneIsLandscape()
        }

        let options: [String: Any]? = request.headers.isEmpty
            ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": request.headers]
        let asset = AVURLAsset(url: request.url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 15

        observeItem(item)
        player.replaceCurrentItem(with: item)

        if request.startTime > 0.5 {
            let target = CMTime(seconds: request.startTime, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                guard let self = self else { return }
                self.player.playImmediately(atRate: self.playbackRate)
            }
        } else {
            player.playImmediately(atRate: playbackRate)
        }

        scheduleAutoHideControls()
        updateNowPlayingInfo()
    }

    func retryCurrent() {
        guard let req = activeRequest else { return }
        open(req)
    }

    func close(resumeInWeb: Bool = false) {
        let finalTime = currentTime
        hideControlsWorkItem?.cancel()
        seekFeedbackWorkItem?.cancel()

        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }

        player.pause()
        clearItemObservers()
        player.replaceCurrentItem(with: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        if isLandscape {
            requestOrientation(.portrait)
        }
        AppDelegate.orientationLock = .allButUpsideDown

        DispatchQueue.main.async {
            self.activeRequest = nil
            self.isPlaying = false
            self.isBuffering = false
            self.isPiPActive = false
            self.errorMessage = nil
            self.seekFeedbackText = nil
            self.onDismiss?(finalTime, resumeInWeb)
        }
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            showControlsTemporarily(autoHide: false)
        } else {
            if duration > 0 && currentTime >= duration - 0.5 {
                player.seek(to: .zero) { [weak self] _ in
                    guard let self = self else { return }
                    self.player.playImmediately(atRate: self.playbackRate)
                }
            } else {
                player.playImmediately(atRate: playbackRate)
            }
            showControlsTemporarily(autoHide: true)
        }
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        if isPlaying {
            player.rate = rate
        }
        updateNowPlayingInfo()
        scheduleAutoHideControls()
    }

    func seek(by delta: Double, showBadge: Bool = false) {
        let maxTime = duration > 0 ? duration : Double.greatestFiniteMagnitude
        let base = currentTime.isFinite ? currentTime : 0
        let target = max(0, min(maxTime, base + delta))
        seek(to: target)

        if showBadge {
            let step = Int(delta.rounded())
            if seekFeedbackText != nil && ((step > 0 && seekFeedbackIsForward) || (step < 0 && !seekFeedbackIsForward)) {
                accumulatedSeekSeconds += abs(step)
            } else {
                accumulatedSeekSeconds = abs(step)
            }
            seekFeedbackIsForward = step >= 0
            seekFeedbackText = "\(accumulatedSeekSeconds)s"

            seekFeedbackWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.seekFeedbackText = nil
                self?.accumulatedSeekSeconds = 0
            }
            seekFeedbackWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: item)
        } else {
            scheduleAutoHideControls()
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        currentTime = clamped
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            self?.updateNowPlayingInfo()
        }
    }

    func beginScrubbing() {
        isScrubbing = true
        hideControlsWorkItem?.cancel()
    }

    func updateScrubbing(to seconds: Double) {
        guard seconds.isFinite else { return }
        currentTime = max(0, duration > 0 ? min(duration, seconds) : seconds)
    }

    func endScrubbing(at seconds: Double) {
        isScrubbing = false
        seek(to: seconds)
        scheduleAutoHideControls()
    }

    func toggleControls() {
        if showControls {
            hideControlsWorkItem?.cancel()
            showControls = false
        } else {
            showControlsTemporarily(autoHide: true)
        }
    }

    func showControlsTemporarily(autoHide: Bool) {
        showControls = true
        if autoHide {
            scheduleAutoHideControls()
        } else {
            hideControlsWorkItem?.cancel()
        }
    }

    func scheduleAutoHideControls() {
        hideControlsWorkItem?.cancel()
        guard isPlaying, !isScrubbing, errorMessage == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isPlaying, !self.isScrubbing, self.errorMessage == nil else { return }
            self.showControls = false
        }
        hideControlsWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    func toggleAspectFill() {
        isAspectFill.toggle()
        attachedLayer?.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
        scheduleAutoHideControls()
    }

    func togglePictureInPicture() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    func toggleOrientation() {
        let targetLandscape = !currentSceneIsLandscape()
        isLandscape = targetLandscape
        requestOrientation(targetLandscape ? .landscapeRight : .portrait)
        scheduleAutoHideControls()
    }

    func refreshOrientationState() {
        let landscape = currentSceneIsLandscape()
        if landscape != isLandscape {
            isLandscape = landscape
        }
    }

    private func currentSceneIsLandscape() -> Bool {
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            return scene.interfaceOrientation.isLandscape
        }
        return UIScreen.main.bounds.width > UIScreen.main.bounds.height
    }

    private func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientationLock = mask
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
            scene.requestGeometryUpdate(prefs) { _ in }
        }
        // Unlock after transition so natural device rotation continues working.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            AppDelegate.orientationLock = .allButUpsideDown
            self?.refreshOrientationState()
        }
    }

    // MARK: - Observations & Now Playing

    private func observePlayerState() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self, !self.isScrubbing else { return }
            let sec = CMTimeGetSeconds(time)
            if sec.isFinite && sec >= 0 {
                self.currentTime = sec
            }
            self.updateNowPlayingInfo()
        }

        let statusObs = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch player.timeControlStatus {
                case .playing:
                    self.isPlaying = true
                    self.isBuffering = false
                    self.scheduleAutoHideControls()
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                @unknown default:
                    break
                }
                self.updateNowPlayingInfo()
            }
        }
        playerObservations.append(statusObs)
    }

    private func observeItem(_ item: AVPlayerItem) {
        let statusObs = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch item.status {
                case .readyToPlay:
                    let dur = CMTimeGetSeconds(item.duration)
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    }
                    self.errorMessage = nil
                    self.updateNowPlayingInfo()
                case .failed:
                    self.isBuffering = false
                    self.isPlaying = false
                    self.showControls = true
                    self.errorMessage = item.error?.localizedDescription ?? "Unable to play this video natively."
                default:
                    break
                }
            }
        }

        let durObs = item.observe(\.duration, options: [.new]) { [weak self] item, _ in
            let dur = CMTimeGetSeconds(item.duration)
            if dur.isFinite && dur > 0 {
                DispatchQueue.main.async {
                    self?.duration = dur
                    self?.updateNowPlayingInfo()
                }
            }
        }

        let rangeObs = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            guard let first = item.loadedTimeRanges.first?.timeRangeValue else { return }
            let end = CMTimeGetSeconds(CMTimeAdd(first.start, first.duration))
            if end.isFinite && end >= 0 {
                DispatchQueue.main.async {
                    self?.bufferedDuration = end
                }
            }
        }

        itemObservations = [statusObs, durObs, rangeObs]

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.isPlaying = false
            self?.showControls = true
        }
    }

    private func clearItemObservers() {
        itemObservations.forEach { $0.invalidate() }
        itemObservations.removeAll()
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }
    }

    private func configureRemoteCommandsIfNeeded() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.activeRequest != nil else { return .noActionableNowPlayingItem }
            self.player.playImmediately(atRate: self.playbackRate)
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.activeRequest != nil else { return .noActionableNowPlayingItem }
            self.player.pause()
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.activeRequest != nil else { return .noActionableNowPlayingItem }
            self.seek(by: 10)
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.activeRequest != nil else { return .noActionableNowPlayingItem }
            self.seek(by: -10)
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self,
                  self.activeRequest != nil,
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .noActionableNowPlayingItem
            }
            self.seek(to: posEvent.positionTime)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let req = activeRequest else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: req.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.isPiPActive = true
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.isPiPActive = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
            self.showControlsTemporarily(autoHide: true)
            completionHandler(true)
        }
    }
}

// MARK: - Native Player Surface & YouTube-Style Overlay UI

struct NativePlayerSurface: UIViewRepresentable {
    @ObservedObject var controller: NativePlayerController

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
        controller.attach(playerLayer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        controller.attach(playerLayer: uiView.playerLayer)
    }
}

struct NativePlayerOverlayView: View {
    @ObservedObject var controller: NativePlayerController

    @State private var dragOffset: CGFloat = 0
    @State private var lastTapDate: Date = .distantPast
    @State private var lastTapZone: Int = 0
    @State private var pendingSingleTap: DispatchWorkItem?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                    .ignoresSafeArea()
                    .opacity(Double(max(0.25, 1.0 - (dragOffset / 320.0))))

                NativePlayerSurface(controller: controller)
                    .ignoresSafeArea()

                // Tap layer: single-tap toggles controls; double-tap left/right seeks -10s/+10s.
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture(count: 1)
                            .onEnded { value in
                                handleSurfaceTap(at: value.location, in: geo.size)
                            }
                    )

                // Double-tap seek visual indicator (YouTube-style left/right badge).
                if let feedback = controller.seekFeedbackText {
                    HStack {
                        if controller.seekFeedbackIsForward { Spacer() }
                        VStack(spacing: 6) {
                            Image(systemName: controller.seekFeedbackIsForward ? "goforward.10" : "gobackward.10")
                                .font(.system(size: 28, weight: .semibold))
                            Text(controller.seekFeedbackIsForward ? "+\(feedback)" : "-\(feedback)")
                                .font(.footnote.weight(.bold).monospacedDigit())
                        }
                        .foregroundStyle(.white)
                        .frame(width: 96, height: 96)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .padding(.horizontal, 36)
                        if !controller.seekFeedbackIsForward { Spacer() }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // Buffering spinner when overlay is hidden.
                if controller.isBuffering && !controller.showControls && controller.errorMessage == nil {
                    ProgressView()
                        .scaleEffect(1.3)
                        .tint(.white)
                        .allowsHitTesting(false)
                }

                // Main YouTube-style overlay controls.
                if controller.showControls && controller.errorMessage == nil {
                    ZStack {
                        // Subtle top & bottom gradients for legible icons/timestamps.
                        VStack(spacing: 0) {
                            LinearGradient(
                                colors: [Color.black.opacity(0.72), Color.clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 110)
                            Spacer()
                            LinearGradient(
                                colors: [Color.clear, Color.black.opacity(0.8)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 130)
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)

                        VStack {
                            topBar
                            Spacer()
                            centerControls
                            Spacer()
                            bottomBar
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 14)
                    }
                    .transition(.opacity)
                }

                // Error overlay with Retry & Web Player fallback.
                if let err = controller.errorMessage {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.yellow)
                        Text("Native Playback Error")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        HStack(spacing: 12) {
                            Button("Retry") {
                                controller.retryCurrent()
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Web Player") {
                                controller.close(resumeInWeb: true)
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)

                            Button("Close") {
                                controller.close(resumeInWeb: false)
                            }
                            .buttonStyle(.bordered)
                            .tint(.secondary)
                        }
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(24)
                }
            }
            .offset(y: dragOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        let dy = value.translation.height
                        let dx = abs(value.translation.width)
                        if dy > 0 && dy > dx * 1.3 {
                            dragOffset = dy
                        }
                    }
                    .onEnded { value in
                        let dy = value.translation.height
                        let predicted = value.predictedEndTranslation.height
                        if dragOffset > 120 || (dy > 60 && predicted > 260) {
                            controller.close(resumeInWeb: false)
                        }
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            dragOffset = 0
                        }
                    }
            )
            .onChange(of: geo.size) { _ in
                controller.refreshOrientationState()
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.showControls)
        .animation(.easeInOut(duration: 0.15), value: controller.seekFeedbackText)
        .statusBarHidden(!controller.showControls)
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                controller.close(resumeInWeb: false)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.black.opacity(0.35), in: Circle())
            }

            Text(controller.activeRequest?.title ?? "Video")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            // Playback speed menu (1x, 1.25x, 1.5x, 2x)
            Menu {
                ForEach(NativePlayerController.availableRates, id: \.self) { rate in
                    Button {
                        controller.setPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text(formatRate(rate))
                            if abs(controller.playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    controller.close(resumeInWeb: true)
                } label: {
                    Label("Play in Web Player", systemImage: "safari")
                }
            } label: {
                Text(formatRate(controller.playbackRate))
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 34)
                    .background(Color.black.opacity(0.45), in: Capsule())
            }

            if controller.isPiPPossible {
                Button {
                    controller.togglePictureInPicture()
                } label: {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.black.opacity(0.35), in: Circle())
                }
            }
        }
    }

    private var centerControls: some View {
        HStack(spacing: 44) {
            Button {
                controller.seek(by: -10, showBadge: true)
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.black.opacity(0.35), in: Circle())
            }

            Button {
                controller.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.5))
                        .frame(width: 68, height: 68)
                    if controller.isBuffering {
                        ProgressView()
                            .scaleEffect(1.2)
                            .tint(.white)
                    } else {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: controller.isPlaying ? 0 : 2)
                    }
                }
            }

            Button {
                controller.seek(by: 10, showBadge: true)
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color.black.opacity(0.35), in: Circle())
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Text("\(formatTime(controller.currentTime)) / \(formatTime(controller.duration))")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.white)

                Spacer()

                Button {
                    controller.toggleAspectFill()
                } label: {
                    Image(systemName: controller.isAspectFill
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }

                Button {
                    controller.toggleOrientation()
                } label: {
                    Image(systemName: controller.isLandscape
                          ? "rectangle.portrait.rotate"
                          : "rectangle.landscape.rotate")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
            }

            ScrubProgressBar(
                currentTime: controller.currentTime,
                bufferedTime: controller.bufferedDuration,
                duration: controller.duration,
                onScrubStart: { controller.beginScrubbing() },
                onScrubChange: { controller.updateScrubbing(to: $0) },
                onScrubEnd: { controller.endScrubbing(at: $0) }
            )
            .frame(height: 28)
        }
    }

    private func handleSurfaceTap(at location: CGPoint, in size: CGSize) {
        let now = Date()
        let width = max(1, size.width)
        let zone: Int
        if location.x < width * 0.35 {
            zone = -1
        } else if location.x > width * 0.65 {
            zone = 1
        } else {
            zone = 0
        }

        if zone != 0 && zone == lastTapZone && now.timeIntervalSince(lastTapDate) < 0.32 {
            pendingSingleTap?.cancel()
            pendingSingleTap = nil
            lastTapDate = now
            controller.seek(by: zone < 0 ? -10 : 10, showBadge: true)
            return
        }

        lastTapDate = now
        lastTapZone = zone
        pendingSingleTap?.cancel()

        if zone == 0 {
            controller.toggleControls()
        } else {
            let work = DispatchWorkItem {
                controller.toggleControls()
            }
            pendingSingleTap = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
        }
    }

    private func formatRate(_ rate: Float) -> String {
        if abs(rate - Float(Int(rate))) < 0.01 {
            return "\(Int(rate))x"
        }
        return String(format: "%gx", rate)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

struct ScrubProgressBar: View {
    let currentTime: Double
    let bufferedTime: Double
    let duration: Double
    let onScrubStart: () -> Void
    let onScrubChange: (Double) -> Void
    let onScrubEnd: (Double) -> Void

    @State private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let safeDuration = duration > 0 ? duration : 1
            let progress = CGFloat(min(1, max(0, currentTime / safeDuration)))
            let buffered = CGFloat(min(1, max(0, bufferedTime / safeDuration)))
            let thumbSize: CGFloat = isDragging ? 18 : 13

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(height: isDragging ? 6 : 4)

                Capsule()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: width * buffered, height: isDragging ? 6 : 4)

                Capsule()
                    .fill(Color(red: 1.0, green: 0.22, blue: 0.34))
                    .frame(width: width * progress, height: isDragging ? 6 : 4)

                Circle()
                    .fill(Color(red: 1.0, green: 0.22, blue: 0.34))
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: max(0, min(width - thumbSize, (width * progress) - (thumbSize / 2))))
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        if !isDragging {
                            isDragging = true
                            onScrubStart()
                        }
                        let ratio = min(1, max(0, value.location.x / width))
                        onScrubChange(Double(ratio) * duration)
                    }
                    .onEnded { value in
                        guard duration > 0 else {
                            isDragging = false
                            return
                        }
                        let ratio = min(1, max(0, value.location.x / width))
                        isDragging = false
                        onScrubEnd(Double(ratio) * duration)
                    }
            )
        }
    }
}

// MARK: - Root Content View & Settings Sheet

struct ContentView: View {
    private static let defaultURL = "http://100.66.41.6:8766"

    @AppStorage("serverURL") private var serverURL: String = ContentView.defaultURL
    @AppStorage("matchFirefoxUA") private var matchFirefoxUA: Bool = false
    @AppStorage("useNativePlayer") private var useNativePlayer: Bool = true
    @StateObject private var store: WebViewStore
    @StateObject private var nativePlayer = NativePlayerController()

    init() {
        let defaults = UserDefaults.standard
        let savedURL = defaults.string(forKey: "serverURL") ?? ContentView.defaultURL
        let firefoxUA = defaults.bool(forKey: "matchFirefoxUA")
        let nativeEnabled = defaults.object(forKey: "useNativePlayer") == nil
            ? true
            : defaults.bool(forKey: "useNativePlayer")
        _store = StateObject(wrappedValue: WebViewStore(
            initialURL: savedURL,
            matchFirefoxUA: firefoxUA,
            useNativePlayer: nativeEnabled
        ))
    }

    var body: some View {
        ZStack {
            Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Discreet top strip: long-press (0.6s) opens Settings without adding chrome.
                Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0)
                    .frame(height: 10)
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 0.6) {
                        store.showSettings = true
                    }

                WebViewContainer(webView: store.webView)
                    .ignoresSafeArea(.container, edges: .bottom)
            }

            if store.isLoading && store.errorMessage == nil && nativePlayer.activeRequest == nil {
                VStack {
                    ProgressView()
                        .tint(.white)
                        .padding(12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .allowsHitTesting(false)
            }

            if let error = store.errorMessage, nativePlayer.activeRequest == nil {
                VStack(spacing: 16) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("Cannot Reach Server")
                        .font(.headline)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Text(serverURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                    HStack(spacing: 12) {
                        Button("Retry") {
                            store.load(urlString: serverURL)
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Change URL") {
                            store.showSettings = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0))
            }

            // Native YouTube-style player mounted above WKWebView; stays live at 1x1 during PiP so browsing continues.
            if nativePlayer.activeRequest != nil {
                if nativePlayer.isPiPActive {
                    NativePlayerSurface(controller: nativePlayer)
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        .allowsHitTesting(false)
                } else {
                    NativePlayerOverlayView(controller: nativePlayer)
                        .transition(.move(edge: .bottom))
                        .zIndex(20)
                }
            }
        }
        .animation(.easeInOut(duration: 0.22), value: nativePlayer.activeRequest != nil)
        .onAppear {
            store.onOpenNativePlayer = { request in
                nativePlayer.open(request)
            }
            nativePlayer.onDismiss = { seconds, resumeInWeb in
                store.syncNativePlayerClosed(at: seconds, resumeInWeb: resumeInWeb)
            }
            store.setNativePlayerEnabled(useNativePlayer)
        }
        .onChange(of: useNativePlayer) { newValue in
            store.setNativePlayerEnabled(newValue)
        }
        .sheet(isPresented: $store.showSettings) {
            SettingsSheet(
                serverURL: $serverURL,
                matchFirefoxUA: $matchFirefoxUA,
                useNativePlayer: $useNativePlayer,
                store: store
            )
        }
    }
}

struct SettingsSheet: View {
    @Binding var serverURL: String
    @Binding var matchFirefoxUA: Bool
    @Binding var useNativePlayer: Bool
    @ObservedObject var store: WebViewStore
    @Environment(\.dismiss) private var dismiss

    @State private var draftURL: String = ""
    @State private var statusNote: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("http://100.66.41.6:8766", text: $draftURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())

                    Button("Save & Connect") {
                        let cleaned = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        serverURL = cleaned
                        store.load(urlString: cleaned)
                        dismiss()
                    }
                    .disabled(draftURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Reload Current Page") {
                        store.reloadOrLoadCurrent()
                        dismiss()
                    }
                }

                Section {
                    Toggle("Use Native Video Player", isOn: $useNativePlayer)
                    Toggle("Pause Windows Archive Sync", isOn: $matchFirefoxUA)
                } header: {
                    Text("Playback & Behavior")
                } footer: {
                    Text("Native player uses AVPlayer with double-tap seek, playback speeds, and Picture-in-Picture. Archive sync pause appends FxiOS to the User-Agent (restart app to apply).")
                }

                Section("Storage") {
                    Button("Clear Cache (Keep Login & Settings)") {
                        store.clearCacheOnly {
                            statusNote = "Cache cleared."
                            store.reloadOrLoadCurrent()
                        }
                    }

                    Button("Reset All Site Data", role: .destructive) {
                        store.clearAllSiteData {
                            statusNote = "Cookies and localStorage cleared."
                            store.load(urlString: serverURL)
                        }
                    }
                }

                if let note = statusNote {
                    Section {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section {
                    Text("Tip: Open this menu anytime with a 3-finger double-tap or by long-pressing the top edge.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("VF Client Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                draftURL = serverURL
            }
        }
    }
}
