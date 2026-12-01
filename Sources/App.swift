import SwiftUI
import WebKit

@main
struct VideoFinderApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }
}

struct ContentView: View {
    @AppStorage("serverURL") private var serverURL: String = "http://100.66.41.6:8766"
    @State private var reloadToken = UUID()
    @State private var loadError: String?
    @State private var showURLSheet = false
    @State private var draftURL = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url = URL(string: serverURL) {
                WebView(url: url, reloadToken: reloadToken, loadError: $loadError)
                    .ignoresSafeArea(.container, edges: .bottom)
            }
            if let err = loadError {
                VStack(spacing: 14) {
                    Text("Cannot reach Video Finder")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Text(serverURL)
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                    HStack(spacing: 12) {
                        Button("Retry") {
                            loadError = nil
                            reloadToken = UUID()
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Change URL") {
                            draftURL = serverURL
                            showURLSheet = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showURLSheet) {
            NavigationStack {
                Form {
                    Section("Server URL (Tailscale)") {
                        TextField("http://100.66.41.6:8766", text: $draftURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                }
                .navigationTitle("Server Settings")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showURLSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let cleaned = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cleaned.isEmpty {
                                serverURL = cleaned
                                loadError = nil
                                reloadToken = UUID()
                            }
                            showURLSheet = false
                        }
                    }
                }
            }
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: WebView
        var lastReloadToken = UUID()
        init(_ parent: WebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loadError = nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loadError = error.localizedDescription
        }
    }
}
