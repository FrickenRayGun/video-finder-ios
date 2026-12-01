import SwiftUI
import WebKit
import AVFoundation
import UIKit

@main
struct VideoFinderApp: App {
    init() {
        // Configure playback category without immediately stealing audio focus from other apps.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        } catch {
            // Non-fatal; inline playback continues normally.
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

final class WebViewStore: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var showSettings = false

    let webView: WKWebView
    private let refreshControl = UIRefreshControl()
    private var lastRequestedURL: String = ""

    init(initialURL: String, matchFirefoxUA: Bool) {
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

        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()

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

        // Subtle 3-finger double-tap opens Settings even while connected.
        let settingsTap = UITapGestureRecognizer(target: self, action: #selector(openSettingsFromGesture))
        settingsTap.numberOfTouchesRequired = 3
        settingsTap.numberOfTapsRequired = 2
        settingsTap.cancelsTouchesInView = false
        settingsTap.delegate = self
        webView.addGestureRecognizer(settingsTap)

        load(urlString: initialURL)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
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

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        DispatchQueue.main.async {
            self.isLoading = true
            self.errorMessage = nil
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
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
        // Ignore expected cancellations (redirects, aborted range requests) and policy handoffs.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        DispatchQueue.main.async {
            self.isLoading = false
            self.refreshControl.endRefreshing()
            self.errorMessage = error.localizedDescription
        }
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let targetURL = navigationAction.request.url else { return nil }
        if targetURL.host == webView.url?.host {
            webView.load(navigationAction.request)
        } else {
            UIApplication.shared.open(targetURL, options: [:], completionHandler: nil)
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let presenter = topViewController() else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let presenter = topViewController() else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        presenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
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

struct ContentView: View {
    private static let defaultURL = "http://100.66.41.6:8766"

    @AppStorage("serverURL") private var serverURL: String = ContentView.defaultURL
    @AppStorage("matchFirefoxUA") private var matchFirefoxUA: Bool = false
    @StateObject private var store: WebViewStore

    init() {
        let savedURL = UserDefaults.standard.string(forKey: "serverURL") ?? ContentView.defaultURL
        let firefoxUA = UserDefaults.standard.bool(forKey: "matchFirefoxUA")
        _store = StateObject(wrappedValue: WebViewStore(initialURL: savedURL, matchFirefoxUA: firefoxUA))
    }

    var body: some View {
        ZStack {
            Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Discreet top strip: long-press (0.6s) opens Settings without cluttering the UI.
                Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0)
                    .frame(height: 10)
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 0.6) {
                        store.showSettings = true
                    }

                WebViewContainer(webView: store.webView)
                    .ignoresSafeArea(.container, edges: .bottom)
            }

            if store.isLoading && store.errorMessage == nil {
                VStack {
                    ProgressView()
                        .tint(.white)
                        .padding(12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .allowsHitTesting(false)
            }

            if let error = store.errorMessage {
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
        }
        .sheet(isPresented: $store.showSettings) {
            SettingsSheet(
                serverURL: $serverURL,
                matchFirefoxUA: $matchFirefoxUA,
                store: store
            )
        }
    }
}

struct SettingsSheet: View {
    @Binding var serverURL: String
    @Binding var matchFirefoxUA: Bool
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
                    Toggle("Pause Windows Archive Sync", isOn: $matchFirefoxUA)
                } header: {
                    Text("Behavior")
                } footer: {
                    Text("Appends FxiOS to the User-Agent so Video Finder pauses CloudArchiver while VF Client is open. Takes effect after restarting the app.")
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
